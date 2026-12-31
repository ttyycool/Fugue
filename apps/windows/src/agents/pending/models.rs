//! Per-draft choices from the host's agent catalog, and the fixed-size
//! model picker. Opening the picker snapshots favorites for stable row order.
pub(in crate::workspace_view::deck) mod handoff;
pub(super) mod live;
mod orchestrator;
mod registered;
pub(super) mod quota;
pub(super) mod permissions;
use super::*;
use crate::chrome::toolbar::sized_glyph;
use composer::Draft;
type Favorites = std::collections::BTreeSet<String>;
const WIDTH: f32 = 528.;
const HEIGHT: f32 = 364.;
const LIST_HEIGHT: f32 = 282.;
const STEP: f32 = 36.;
const LIMIT: usize = 8;
#[derive(Debug, Clone)]
pub(super) struct Model {
    agent: Preset,
    command: Option<registered::Command>,
    id: String,
    label: String,
    detail: String,
    efforts: Vec<String>,
    default_effort: Option<String>,
    speeds: Vec<(String, String)>,
    speed_help: HashMap<String, String>,
    default_speed: Option<String>,
    is_default: bool,
    hidden: bool,
}
fn star(side: f32, filled: bool, ink: Hsla) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |b, _, w, _| {
            let mut path = if filled {
                gpui::PathBuilder::fill()
            } else {
                gpui::PathBuilder::stroke(px(1.05))
            };
            for i in 0..10 {
                let angle = i as f32 * std::f32::consts::PI / 5.;
                let radius = if i % 2 == 0 { side * 0.45 } else { side * 0.21 };
                let pt = b.center() + gpui::point(px(angle.sin() * radius), px(-angle.cos() * radius));
                if i == 0 {
                    path.move_to(pt);
                } else {
                    path.line_to(pt);
                }
            }
            path.close();
            if let Ok(path) = path.build() {
                w.paint_path(path, ink);
            }
        },
    )
    .size(px(side))
    .flex_shrink_0()
}

fn bolt(ink: Hsla) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |b, _, w, _| {
            let pt = |x, y| b.origin + gpui::point(px(x), px(y));
            let mut path = gpui::PathBuilder::fill();
            path.move_to(pt(5.6, 0.));
            for (x, y) in [(0., 6.2), (3., 6.2), (1.6, 11.), (7., 4.6), (4.1, 4.6)] {
                path.line_to(pt(x, y));
            }
            path.close();
            if let Ok(path) = path.build() {
                w.paint_path(path, ink);
            }
        },
    )
    .w(px(7.))
    .h(px(11.))
    .flex_shrink_0()
}

fn name(v: &str) -> String {
    if v.eq_ignore_ascii_case("xhigh") {
        return "Extra High".into();
    }
    let mut chars = v.chars();
    match chars.next() {
        Some(c) => c.to_uppercase().chain(chars).collect(),
        None => String::new(),
    }
}
fn array(v: &Value) -> &[Value] {
    v.as_array().map_or(&[], |v| v.as_slice())
}
fn text(v: &Value) -> &str {
    v.as_str().unwrap_or("").trim()
}
impl Model {
    fn key(&self) -> String {
        if let Some(id) = self.command_id() {
            return format!("command:{id}::{}", self.id);
        }
        format!("{}::{}", self.agent.id, self.id)
    }
    fn effort(&self, value: &str) -> Option<&String> {
        self.efforts.iter().find(|e| e.eq_ignore_ascii_case(value))
    }
    fn from_wire(agent: Preset, data: &Value) -> Self {
        let id = text(&data["id"]);
        let label = text(&data["label"]);
        let efforts: Vec<_> = array(&data["efforts"])
            .iter()
            .map(text)
            .filter(|v| !v.is_empty())
            .map(str::to_owned)
            .collect();
        let default_effort = efforts
            .iter()
            .find(|e| e.eq_ignore_ascii_case(text(&data["default_effort"])))
            .cloned();
        let mut speeds: Vec<(String, String)> = vec![];
        let mut speed_help = HashMap::new();
        if agent.id == "codex" {
            for tier in array(&data["speeds"]) {
                let id = text(&tier["id"]);
                if id.is_empty() || id == "default" || speeds.iter().any(|(k, _)| k == id) {
                    continue;
                }
                let title = text(&tier["name"]);
                let help = text(&tier["description"]);
                if !help.is_empty() {
                    speed_help.insert(id.to_owned(), help.to_owned());
                }
                speeds.push((
                    id.to_owned(),
                    if !title.is_empty() {
                        title.to_owned()
                    } else if id == "priority" {
                        "Fast".into()
                    } else {
                        name(id)
                    },
                ));
            }
        }
        Self {
            agent,
            command: None,
            id: id.into(),
            label: if label.is_empty() { id } else { label }.to_owned(),
            detail: text(&data["description"]).into(),
            efforts,
            default_effort,
            default_speed: speeds
                .iter()
                .find(|(id, _)| id == text(&data["default_speed"]))
                .map(|(id, _)| id.clone()),
            speeds,
            speed_help,
            is_default: data["is_default"] == true,
            hidden: data["hidden"] == true,
        }
    }
    fn fallback(agent: Preset) -> Self {
        Self {
            label: format!("{} (CLI default)", agent.title),
            is_default: true,
            ..Self::from_wire(agent, &Value::Null)
        }
    }
}
pub(super) fn catalog(data: &Value) -> Vec<Model> {
    let mut rows = vec![];
    for agent in installed(data).unwrap_or_default() {
        let Some(entry) = array(&data["agents"]).iter().find(|a| a["id"] == agent.id) else {
            continue;
        };
        let mut provider: Vec<Model> = vec![];
        for raw in array(&entry["models"]) {
            let m = Model::from_wire(agent, raw);
            if !m.id.is_empty() && !provider.iter().any(|item| item.id == m.id) {
                provider.push(m);
            }
        }
        if agent.id == "claude" {
            if let Some(mut default) = provider.iter().find(|m| m.is_default).cloned() {
                default.label = format!("Default ({})", default.label);
                default.id.clear();
                default.hidden = false;
                for m in &mut provider {
                    m.is_default = false;
                }
                provider.insert(0, default);
            }
        }
        if provider.is_empty() {
            provider.push(Model::fallback(agent));
        }
        rows.extend(provider);
    }
    rows
}
#[derive(Clone, Default)]
pub(super) struct Options {
    pub(super) permissions: permissions::Launch,
    models: Vec<Model>,
    roles: orchestrator::Roles,
    commands: registered::Directory,
    custom_provider: bool,
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    sample_quota: Option<Arc<fugue_protocol::AgentQuotaSnapshot>>,
    picked: Option<String>,
    effort: Option<String>,
    speed: Option<String>,
    pending: Option<Uuid>,
    failed: bool,
}
impl Options {
    pub(super) fn command_name(&self) -> Option<String> {
        self.commands.name.clone()
    }
    fn selected(&self, agent: Preset) -> Option<&Model> {
        let mut models = self.models.iter().filter(|m| m.agent == agent
            && m.command_id() == self.commands.picked.as_deref());
        if self.on_command() {
            return models.find(|m| self.picked.as_ref() == Some(&m.key()));
        }
        models
            .clone()
            .find(|m| self.picked.as_deref() == Some(m.key().as_str()))
            .or_else(|| models.clone().find(|m| m.is_default))
            .or_else(|| models.next())
    }
    fn choose(&mut self, index: usize, same_agent: bool) {
        let Some(model) = self.models.get(index) else {
            return;
        };
        let same_agent = same_agent && self.commands.picked.as_deref() == model.command_id();
        self.commands.picked = model.command_id().map(str::to_owned);
        self.commands.name = model.command.as_ref().map(|c| c.name.clone());
        let initial = self.picked.is_none() || !same_agent;
        self.picked = Some(model.key());
        self.effort = self
            .effort
            .take()
            .filter(|_| same_agent)
            .and_then(|old| model.effort(&old).cloned())
            .or_else(|| model.default_effort.clone())
            .or_else(|| model.efforts.first().cloned());
        self.speed = if initial {
            model.default_speed.clone()
        } else {
            self.speed
                .take()
                .filter(|speed| same_agent && model.speeds.iter().any(|(id, _)| id == speed))
        };
    }
    pub(super) fn replace(&mut self, models: Vec<Model>, agent: Preset) {
        // During a live command its provider's regular rows are absent even
        // from global search and favorites, including a staged handoff.
        let mut models = models;
        if self.commands.running.is_some() {
            models.retain(|m| m.agent != agent);
        }
        self.roles.reconcile(&models);
        let previous = std::mem::replace(&mut self.models, models);
        self.models.extend(previous.into_iter().filter(|m| m.command.is_some()));
        if self.on_command() { return; }
        let i = self
            .selected(agent)
            .and_then(|m| self.models.iter().position(|r| std::ptr::eq(m, r)));
        if let Some(index) = i {
            self.choose(index, true);
        } else {
            self.picked = None;
            self.effort = None;
            self.speed = None;
        }
    }
    pub(super) fn apply(&self, agent: Preset, params: &mut Value) {
        self.permissions.apply(agent, params);
        if let Some(id) = &self.commands.picked { params["command_id"] = json!(id); }
        let Some(model) = self.selected(agent) else {
            return;
        };
        let id = model.id.as_str();
        if model.orchestrator() {
            self.roles.apply(id, &self.models, params);
            return;
        }
        if !id.is_empty() && !(agent.id == "claude" && id.eq_ignore_ascii_case("default")) {
            params["model"] = json!(id);
        }
        let same = self.picked.as_deref() == Some(model.key().as_str());
        let effort = if same {
            self.effort.as_ref()
        } else {
            model.default_effort.as_ref()
        };
        if let Some(effort) = effort.and_then(|e| model.effort(e)) {
            let lower = effort.to_ascii_lowercase();
            match agent.id {
                "codex"
                    if matches!(
                        lower.as_str(),
                        "none" | "minimal" | "low" | "medium" | "high" | "xhigh" | "max" | "ultra"
                    ) =>
                {
                    params["effort"] = json!(lower)
                }
                "claude" => params["effort"] = json!(effort),
                "agy" if orchestrator::supports_effort(id) => params["effort"] = json!(effort),
                _ => {}
            }
        }
        if let Some(tier) = self.speed.as_ref().filter(|tier| {
            same && agent.id == "codex" && model.speeds.iter().any(|(k, _)| k == *tier)
        }) {
            params["speed"] = json!(tier);
            if tier == "priority" {
                params["fast_mode"] = json!(true);
            }
        }
    }
}

fn path() -> std::path::PathBuf {
    FuguePreferences::config_path().with_file_name("agents-favorite-models.json")
}
fn favorites() -> Favorites {
    std::fs::read(path())
        .ok()
        .and_then(|data| serde_json::from_slice(&data).ok())
        .unwrap_or_default()
}
pub(in crate::workspace_view::deck) struct Picker {
    pub field: Draft,
    blink: settings_line::CaretTimer,
    provider: Option<Preset>,
    command: Option<String>,
    manual: bool,
    spare: Draft,
    more: bool,
    order: Favorites,
    starred: Favorites,
    last_query: String,
    scroll: ScrollHandle,
    rail: ScrollHandle,
    anchor: Option<gpui::Bounds<Pixels>>,
    pub(in crate::workspace_view::deck) restore_focus: bool,
    since: Instant,
    opening_from: f32,
    pub(in crate::workspace_view::deck) close: Option<(Instant, f32)>,
}
impl Picker {
    fn new(tab: &Tab, restore_focus: bool, anchor: Option<gpui::Bounds<Pixels>>) -> Self {
        let mut pick = Self::for_provider(tab.selected, favorites());
        pick.command = tab.options.commands.picked.clone();
        pick.anchor = anchor;
        pick.restore_focus = restore_focus;
        if let Catalog::Ready(list) = &tab.catalog {
            if let Some(i) = tab.options.command_index().map(|i| list.len() + i)
                .or_else(|| list.iter().position(|p| *p == tab.selected)) {
                pick.rail.set_offset(gpui::point(
                    px(0.),
                    -px((67. + 37. * i as f32 - 160.).max(0.)),
                ));
            }
        }
        pick.reveal(tab);
        pick
    }
    fn for_provider(provider: Preset, starred: Favorites) -> Self {
        let mut field = Draft::filter();
        field.line.focus("", false);
        Self {
            field,
            blink: Default::default(),
            provider: Some(provider),
            command: None,
            manual: false,
            spare: Draft::filter(),
            more: false,
            order: starred.clone(),
            starred,
            last_query: String::new(),
            scroll: Default::default(),
            rail: Default::default(),
            anchor: None,
            restore_focus: false,
            since: Instant::now(),
            opening_from: 0.,
            close: None,
        }
    }
    fn browse(&mut self, provider: Option<Preset>) {
        if self.command.take().is_none() && self.provider == provider {
            return;
        }
        self.focus_manual(false);
        self.spare = Draft::filter();
        self.provider = provider;
        self.order.clone_from(&self.starred);
        self.more = false;
        // A search spans every provider. Switching tabs only changes the
        // list to return to when the user clears the search.
        if self.field.text.trim().is_empty() {
            self.scroll.set_offset(Default::default());
        }
    }
    fn reveal(&mut self, t: &Tab) {
        let models = &t.options.models;
        let Some(model) = t.options.selected(t.selected) else {
            return;
        };
        let (rows, more) = self.rows(models);
        if more > 0 && !rows.iter().any(|&i| std::ptr::eq(&models[i], model)) {
            self.more = true;
        }
        if let Some(i) = self
            .rows(models)
            .0
            .iter()
            .position(|&i| std::ptr::eq(&models[i], model))
        {
            self.scroll.set_offset(gpui::point(
                px(0.),
                -px((23. + i as f32 * STEP - LIST_HEIGHT / 2.).max(0.)),
            ));
        }
    }
    fn rows(&self, models: &[Model]) -> (Vec<usize>, usize) {
        let q = self.search_field().text.trim().to_lowercase();
        let mut rows: Vec<usize> = models
            .iter()
            .enumerate()
            .filter_map(|(i, m)| {
                let include = if q.is_empty() {
                    m.command_id() == self.command.as_deref() && self.provider
                        .map_or_else(|| self.starred.contains(&m.key()), |a| a == m.agent)
                } else {
                    m.command.as_ref().is_some_and(|c| c.name.to_lowercase().contains(&q))
                        || [&m.id, &m.label, &m.detail, m.agent.short()]
                        .iter()
                        .any(|s| s.to_lowercase().contains(&q))
                };
                include.then_some(i)
            })
            .collect();
        if !q.is_empty() {
            return (rows, 0);
        }
        rows.sort_by_key(|&i| {
            let m = &models[i];
            (
                m.hidden,
                self.provider.is_some() && !self.order.contains(&m.key()),
            )
        });
        let keep = rows
            .iter()
            .take_while(|&&i| !models[i].hidden)
            .count()
            .min(LIMIT);
        let more = rows.len() - keep;
        if !self.more {
            rows.truncate(keep);
        }
        (rows, more)
    }
    fn row_at<'a>(&self, models: &'a [Model], visible: usize, expected: Option<&str>) -> Option<&'a Model> {
        let (rows, _) = self.rows(models);
        let model = models.get(*rows.get(visible)?)?;
        // A catalog response can replace a row between pointer down and up.
        // Keyboard shortcuts always resolve against the current visible list.
        expected.is_none_or(|id| id == model.key()).then_some(model)
    }
    fn progress(&self) -> f32 {
        if let Some((start, from)) = self.close {
            transition::fade(from, false, start.elapsed().as_secs_f32())
        } else {
            transition::fade(self.opening_from, true, self.since.elapsed().as_secs_f32())
        }
    }
}
impl Agents {
    pub(in crate::workspace_view::deck) fn hide_models(&mut self, cx: &mut Context<Self>) {
        if let Some(view) = self.pending.picker.as_mut() {
            if view.close.is_some() {
                return;
            }
            view.field.line.blur();
            view.blink.stop();
            view.close = Some((Instant::now(), view.progress()));
            self.composer.focused = view.restore_focus;
            if view.restore_focus {
                if let Some(draft) = self.composer.draft() {
                    draft.line.restart_blink();
                }
            }
            cx.notify();
        }
    }
    fn toggle_models(&mut self, cx: &mut Context<Self>) {
        if self.switching_permission() {
            return;
        }
        if self
            .pending
            .picker
            .as_ref()
            .is_some_and(|v| v.close.is_none())
        {
            self.hide_models(cx);
            return;
        }
        self.discover_running(cx);
        if let Some(client) = self.model_tab().and_then(Tab::target) {
            client.refresh_quota();
        }
        let Some(t) = self
            .model_tab()
            .filter(|t| !t.busy() && t.has_providers())
        else {
            return;
        };
        // A second click during dismissal reverses the same panel at its
        // current scale, preserving the filter, scroll offset and anchor.
        let key = t.row.key;
        let restore = self.composer.focused;
        let view = if self.pending.picker.as_ref().is_some_and(|p| p.progress() > 0.) {
            let mut closing = self.pending.picker.take().unwrap();
            closing.opening_from = closing.progress();
            closing.close = None;
            closing.since = Instant::now();
            closing.restore_focus = restore;
            closing.field.line.restart_blink();
            closing
        } else {
            Picker::new(t, restore, self.pending.anchor.get())
        };
        self.pending.end_edit();
        self.composer.blur();
        self.drawer.blur();
        self.inspector.blur();
        self.inspector.cover_web();
        self.pending.picker = Some(view);
        self.refresh_commands(key, cx);
        cx.notify();
    }
    fn choose_row(&mut self, visible: usize, expected: Option<&str>, cx: &mut Context<Self>) {
        let Some(tab) = self.model_tab() else {
            return;
        };
        let Some(view) = self.pending.picker.as_ref() else {
            return;
        };
        let Some(m) = view.row_at(&tab.options.models, visible, expected) else {
            return;
        };
        self.choose_model(m.clone(), cx);
    }
    fn choose_model(&mut self, chosen: Model, cx: &mut Context<Self>) {
        let Some(tab) = self.model_tab() else { return };
        let key = tab.row.key;
        let m = &chosen;
        if !self.can_pick(m)
            || tab.options.picked.as_ref() == Some(&m.key())
                && self
                    .pending
                    .running
                    .get(&key)
                    .is_none_or(|l| l.label().0.eq_ignore_ascii_case(&m.label))
        {
            return;
        }
        if self.stage_handoff(key, &chosen, cx) {
            return;
        }
        let Some(t) = self.pending.model_mut(key) else {
            return;
        };
        let Some(index) = t
            .options
            .models
            .iter()
            .position(|m| m.key() == chosen.key())
        else {
            return;
        };
        let agent = t.options.models[index].agent;
        if matches!(t.status, Status::Rejected(_)) { t.status = Status::Ready; }
        t.options.choose(index, t.selected == agent);
        t.selected = agent;
        t.row.icon = agent.icon();
        if let Some(live) = self.pending.running.get_mut(&key) {
            live.reconcile_speed();
            live.picked(true);
        }
        self.sync(cx);
        cx.notify();
    }
    fn star_model(&mut self, key: &str, cx: &mut Context<Self>) {
        let Some(view) = &mut self.pending.picker else {
            return;
        };
        if !view.starred.remove(key) {
            view.starred.insert(key.into());
        }
        let file = path();
        if let Some(folder) = file.parent() {
            let _ = std::fs::create_dir_all(folder);
        }
        if let Ok(bytes) = serde_json::to_vec(&view.starred) {
            let _ = std::fs::write(file, bytes);
        }
        cx.notify();
    }
    pub(in crate::workspace_view::deck) fn model_key(
        &mut self,
        e: &KeyDownEvent,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> bool {
        let k = &e.keystroke;
        let ctrl = k.modifiers.control && !k.modifiers.alt;
        let key = k.key.as_str();
        if ctrl
            && k.modifiers.shift
            && key == "m"
            && self.model_tab().is_some()
            && self.search.is_none()
        {
            if !e.is_held {
                self.toggle_models(cx);
            }
            cx.stop_propagation();
            return true;
        }
        if !self
            .pending
            .picker
            .as_ref()
            .is_some_and(|v| v.close.is_none())
        {
            return false;
        }
        #[cfg(windows)]
        crate::terminal::ime::finish_if_ended(self, w, cx);
        let view = self.pending.picker.as_mut().unwrap();
        let field = &mut view.field;
        if field.line.composition_id().is_some() {
            if matches!(key, "escape" | "enter" | "up" | "down") {
                cx.stop_propagation();
            }
            return true;
        }
        if key == "escape" {
            self.hide_models(cx);
        } else if view.manual && key == "enter" {
            if !e.is_held { self.use_manual(false, cx); }
        } else if ctrl && key == "k" {
            self.composer.focused = view.restore_focus;
            self.pending.picker = None;
            return false;
        } else if ctrl
            && !k.modifiers.shift
            && matches!(key, "1" | "2" | "3" | "4" | "5" | "6" | "7" | "8" | "9")
        {
            if !e.is_held {
                self.choose_row(usize::from(key.as_bytes()[0] - b'1'), None, cx);
            }
        } else if field.line.key(&mut field.text, k, false, cx).is_none() && !ctrl {
            return true;
        }
        cx.notify();
        cx.stop_propagation();
        true
    }

    pub(super) fn refresh_models(&mut self, key: Key, refresh: bool, cx: &mut Context<Self>) {
        let running = self.pending.running.contains_key(&key);
        let Some(tab) = self.pending.model_mut(key) else {
            return;
        };
        let Catalog::Ready(list) = &tab.catalog else {
            return;
        };
        if list.is_empty() || tab.options.pending.is_some() {
            return;
        }
        if tab.options.models.is_empty() && !tab.options.on_command() {
            tab.options.replace(
                list.iter().copied().map(Model::fallback).collect(),
                tab.selected,
            );
        }
        let Some(client) = tab.target() else {
            tab.options.failed = true;
            cx.notify();
            return;
        };
        let block_id = if running {
            tab.row.pane.upgrade().and_then(|p| p.block_id.clone())
        } else {
            None
        };
        let agents = list.clone();
        let ticket = Uuid::new_v4();
        tab.options.pending = Some(ticket);
        tab.options.failed = false;
        cx.notify();
        let worker = crate::remote::runtime().spawn(async move {
            // A running terminal can hand over to any installed CLI on its own host.
            let ids = if running {
                None
            } else {
                Some(agents.iter().map(|p| p.id).collect::<Vec<_>>())
            };
            let raw = client
                .call_rpc_async(
                    "agent.catalog",
                    json!({"models":true,"agents":ids,"refresh":refresh,"block_id":block_id}),
                )
                .await
                .ok()?;
            let models = catalog(&raw);
            let permissions = permissions::Launch::read(&raw);
            let custom_provider = array(&raw["agents"]).iter().any(|a| {
                a["id"] == "codex" && !matches!(text(&a["model_provider"]), "" | "openai")
            });
            if running {
                let installed = installed(&raw)?;
                (!installed.is_empty()).then_some((installed, models, permissions, custom_provider))
            } else {
                agents
                    .iter()
                    .all(|a| models.iter().any(|m| m.agent == *a))
                    .then_some((agents, models, permissions, custom_provider))
            }
        });
        cx.spawn(async move |weak, cx| {
            let models = worker.await.ok().flatten();
            let _ = weak.update(cx, |v, cx| {
                let Some(t) = v.pending.model_mut(key) else {
                    return;
                };
                if t.options.pending != Some(ticket) {
                    return;
                }
                t.options.pending = None;
                t.options.failed = models.is_none();
                if let Some((mut agents, mut models, permissions, custom_provider)) = models {
                    t.options.custom_provider = custom_provider;
                    t.options.permissions.refresh(permissions);
                    if !t.options.on_command() && !agents.contains(&t.selected) {
                        agents.push(t.selected);
                        models.push(Model::fallback(t.selected));
                    }
                    t.catalog = Catalog::Ready(agents);
                    t.options.replace(models, t.selected);
                    v.align_running(key);
                }
                cx.notify();
            });
        })
        .detach();
    }
    pub(in crate::workspace_view::deck) fn model_trigger(
        &self,
        p: Palette,
        compact: bool,
        cx: &mut Context<Self>,
    ) -> Option<gpui::AnyElement> {
        let t = self.model_tab()?;
        if !t.has_providers() {
            return None;
        }
        let anchor = self.pending.anchor.clone();
        let current = t.options.selected(t.selected);
        let live = self.pending.running.get(&t.row.key).filter(|_| self.handoff_tab().is_none());
        let (label, effort) = live.map(|l| l.label())
            .unwrap_or_else(|| {
                (
                    current
                        .map(|m| m.label.clone())
                        .unwrap_or_else(|| t.selected.title.into()),
                    t.options.effort.clone(),
                )
            });
        let zh = self.language.is_chinese();
        let open = self.pending.picker.as_ref().is_some_and(|view| view.close.is_none());
        let handoff = self.handoff_tab().is_some()
            && (!self.thread.transcript_read || !self.thread.messages.is_empty());
        let waiting = live.is_some_and(|l| l.busy());
        let help = self.model_notice(zh).unwrap_or_else(|| {
            if zh { "切换 Agent 与模型 · 推理深度与权限" }
            else { "Change agent, model, reasoning effort and permissions" }
        });
        let command = t.options.commands.name.clone();
        let prefix = command.as_ref().map_or(String::new(), |n| format!("{n} · "));
        let tip = format!("{prefix}{label} · {help} (Ctrl+Shift+M)");
        let (label, effort, tip) = if current.is_some_and(Model::orchestrator)
            && (live.is_none() || t.options.picked.is_some())
        {
            t.options.roles.trigger(&t.options.models)
        } else {
            (label, effort, tip)
        };
        let button = div()
            .id("deck-model-trigger")
            .min_w(px(31.))
            .overflow_hidden()
            .relative()
            .flex()
            .items_center()
            .gap(px(6.))
            .px(px(8.))
            .h(px(28.))
            .rounded(px(8.))
            .text_color(p.ink)
            .when(handoff, |s| {
                s.bg(p.accent_soft())
                    .text_color(p.accent())
                    .border_1()
                    .border_color(p.accent().opacity(0.45))
            })
            .when(!handoff && open, |s| s.bg(p.selected))
            .when(!handoff && !open, |s| s.hover(move |s| s.bg(p.hover)))
            .deck_help(tip.clone())
            .child(inline_icon(t.selected.icon(), self.theme.dark))
            .when_some(command, |s, n| s.child(div().max_w(px(130.)).min_w_0().truncate()
                .text_size(px(12.5)).text_color(p.muted).child(n)))
            .child(
                div()
                    .max_w(px(184.))
                    .min_w_0()
                    .truncate()
                    .text_size(px(12.5))
                    .font_weight(FontWeight::MEDIUM)
                    .child(label),
            )
            .when_some(effort.as_deref().filter(|_| !compact), |s, e| {
                s.child(div().flex_shrink_0().text_size(px(11.5))
                    .font_weight(FontWeight::MEDIUM).text_color(p.muted).child(name(e)))
            })
            .when(t.options.speed.is_some(), |s| s.child(bolt(p.amber())))
            .when(waiting, |s| {
                s.child(div().flex_shrink_0().size(px(5.)).rounded_full().bg(p.accent()))
            })
            .child(
                gpui::canvas(
                    |_, _, _| (),
                    move |bounds, _, _, _| anchor.set(Some(bounds)),
                )
                .absolute()
                .inset_0(),
            )
            .on_click(cx.listener(|v, _, w, cx| {
                v.focus.focus(w);
                v.toggle_models(cx);
            }));
        Some(button.into_any_element())
    }
    fn browse_models(&mut self, provider: Option<Preset>, cx: &mut Context<Self>) {
        if let Some(view) = &mut self.pending.picker {
            view.browse(provider);
            cx.notify();
        }
    }

    fn model_rail(
        &self,
        p: Palette,
        view: &Picker,
        t: &Tab,
        providers: &[Preset],
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        let favorites = if self.language.is_chinese() { "已收藏模型" } else { "Favorite models" };
        let mut rail = div()
            .id("model-providers")
            .w(px(46.))
            .h_full()
            .flex_shrink_0()
            .rounded_tl(px(12.))
            .py(px(8.))
            .bg(p.sidebar)
            .overflow_y_scroll()
            .track_scroll(&view.rail);
        for (n, provider) in std::iter::once(None)
            .chain(providers.iter().copied().map(Some))
            .enumerate()
        {
            if provider.is_some_and(|a| t.options.commands.running.is_some()
                && self.pending.running.get(&t.row.key).is_some_and(|l| l.tab.selected == a)) { continue; }
            let on = view.command.is_none() && provider == view.provider;
            let quota = provider.and_then(|a| self.account_quota(t, a));
            let name = provider.map_or(favorites, Preset::short);
            let icon = if let Some(a) = provider {
                crate::program::tile(a.icon(), self.theme.dark, false, true)
                    .size(px(22.))
                    .into_any_element()
            } else {
                star(14., true, if on { p.amber() } else { p.tertiary() }).into_any_element()
            };
            let item = div()
                .id(("agent-rail", n))
                .relative()
                .ml(px(2.))
                .w(px(42.))
                .h(px(32.))
                .when(n < providers.len(), |s| s.mb(px(5.)))
                .map(|item| match &quota {
                    Some(q) => item.quota_help(format!("{name}\n{}", q.help())),
                    None => item.deck_help(name),
                })
                .flex()
                .items_center()
                .justify_center()
                .group("provider")
                .child(
                    div()
                        .size(px(32.))
                        .rounded(px(8.))
                        .flex()
                        .items_center()
                        .justify_center()
                        .when(on, |s| s.bg(p.selected))
                        .when(!on, |s| s.group_hover("provider", move |s| s.bg(p.hover)))
                        .child(icon),
                )
                .children(quota.and_then(|q| q.warning(p)))
                .when(on, |s| {
                    s.child(
                        div()
                            .absolute()
                            .right(px(2.))
                            .top(px(8.5))
                            .w(px(2.5))
                            .h(px(15.))
                            .rounded_full()
                            .bg(p.accent()),
                    )
                })
                .on_click(cx.listener(move |v, _, _, cx| v.browse_models(provider, cx)));
            rail = rail.child(item);
            if n == 0 {
                rail = rail.child(
                    div()
                        .mx(px(11.))
                        .h(px(1.))
                        .mb(px(5.))
                        .bg(p.card_border()),
                );
            }
        }
        rail.children(self.command_rail(view, t, p, cx)).into_any_element()
    }

    fn model_list(
        &self,
        p: Palette,
        view: &Picker,
        t: &Tab,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        let zh = self.language.is_chinese();
        let o = &t.options;
        let d = view.search_field();
        let command = view.command.clone();
        let loading = o.loading(view);
        let failed = o.failed_for(view);
        let mut theme = self.theme;
        theme.foreground = p.ink;
        theme.secondary = p.tertiary();
        theme.accent_solid = p.accent();
        let target = cx.entity();
        let focus = self.focus.clone();
        let editing = !view.manual && view.close.is_none() && !self.permission_menu_open();
        let search = div()
            .relative()
            .flex_1()
            .min_w_0()
            .h(px(22.))
            .cursor_text()
            .child(d.line.field(
                &d.text,
                if zh {
                    "搜索全部模型…"
                } else {
                    "Search all models…"
                },
                editing,
                false,
                false,
                12.2,
                theme,
            ))
            .when(editing, |s| {
                s.child(
                    gpui::canvas(
                        |_, _, _| (),
                        move |b, _, w, cx| {
                            w.handle_input(&focus, ElementInputHandler::new(b, target), cx)
                        },
                    )
                    .absolute()
                    .inset_0(),
                )
            })
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(|v, e: &MouseDownEvent, w, cx| {
                    v.focus.focus(w);
                    if let Some(m) = &mut v.pending.picker {
                        m.focus_manual(false);
                        m.field.line.down(&m.field.text, e);
                        cx.notify();
                    }
                }),
            );
        let key = t.row.key;
        let clear = if zh { "清除搜索" } else { "Clear search" };
        let refresh = if zh { "刷新 CLI 可用模型列表" } else { "Refresh available CLI models" };
        let head = div()
            .h(px(38.))
            .w_full()
            .flex()
            .items_center()
            .px(px(12.))
            .gap(px(7.))
            .border_b_1()
            .border_color(p.ink.opacity(0.08))
            .child(sized_glyph("switcher-search", p.tertiary(), false, 14.))
            .child(search)
            .when(!d.text.is_empty(), |s| {
                s.child(
                    div()
                        .id("models-clear")
                        .deck_help(clear)
                        .child(sized_glyph("clear-filter", p.tertiary(), false, 13.))
                        .on_click(cx.listener(|v, _, _, cx| {
                            if let Some(m) = &mut v.pending.picker {
                                m.field = Draft::filter();
                                m.field.line.focus("", false);
                                cx.notify();
                            }
                        })),
                )
            })
            .child(
                div()
                    .id("models-reload")
                    .deck_help(refresh)
                    .rounded(px(4.))
                    .p(px(2.))
                    .hover(move |s| s.bg(p.hover))
                    .when(loading, |s| {
                        s.child(empty::progress_wheel(view.since, p.tertiary(), self.motion, 12.))
                    })
                    .when(!loading, |s| {
                        s.child(crate::chrome::pane_symbol(
                            "refresh",
                            if failed { p.accent() } else { p.muted },
                        ))
                    })
                    .on_click(cx.listener(move |v, _, _, cx| {
                        if let Some(id) = &command { v.browse_command(id.clone(), true, cx); }
                        else { v.refresh_models(key, true, cx); }
                    })),
            );
        let searching = !d.text.trim().is_empty();
        let (rows, more) = if !searching && o.show_placeholder(view) {
            (Vec::new(), 0)
        } else {
            view.rows(&o.models)
        };
        let footer = view.provider.filter(|_| !searching && view.command.is_none())
            .and_then(|a| self.account_quota(t, a).map(|q| q.footer(p)));
        let mut list = div()
            .id("models-list")
            .w_full()
            .h(px(LIST_HEIGHT - footer.as_ref().map_or(0., |(h, _)| *h)))
            .px(px(6.))
            .py(px(5.))
            .overflow_y_scroll()
            .track_scroll(&view.scroll);
        if !searching && o.show_placeholder(view) {
            list = list.child(self.command_placeholder(p, view, t, cx));
        } else if rows.is_empty() && more == 0 {
            let favorites = !searching && view.provider.is_none();
            let hint = match (favorites, zh) {
                (true, true) => "暂无收藏模型，点击星标加入常用",
                (true, false) => "No favorites yet. Star a model to add it here.",
                (false, true) => "未找到匹配的模型",
                (false, false) => "No matching models",
            };
            let ink = p.tertiary().opacity(0.6);
            let icon = if favorites {
                star(20., false, ink).into_any_element()
            } else {
                sized_glyph("switcher-search", ink, false, 20.).into_any_element()
            };
            list = list.child(
                div()
                    .size_full()
                    .px(px(12.))
                    .flex()
                    .flex_col()
                    .justify_center()
                    .items_center()
                    .gap(px(7.))
                    .text_center()
                    .text_size(px(11.5))
                    .text_color(p.tertiary())
                    .child(icon)
                    .child(hint),
            );
        }
        for (n, &i) in rows.iter().enumerate() {
            let model = &o.models[i];
            let key = model.key();
            let selected = o.picked.as_ref() == Some(&key);
            let favorite = view.starred.contains(&key);
            let tag = if searching || view.provider.is_none() {
                model.command.as_ref().map_or(model.agent.short(), |c| c.name.as_str())
            } else if model.is_default && !selected {
                if zh {
                    "默认"
                } else {
                    "Default"
                }
            } else {
                ""
            };
            let expected = key.clone();
            let row_id = gpui::SharedString::from(format!("model-row-{key}"));
            let locked = if zh { "当前 Agent 无法在运行时切换此模型" } else { "This model cannot be switched while the agent is running." };
            let main = div()
                .id(gpui::SharedString::from(format!("pick-model-{key}")))
                .when(!self.can_pick(model), |s| {
                    s.opacity(0.52).deck_help(locked)
                })
                .flex_1()
                .min_w_0()
                .h_full()
                .flex()
                .items_center()
                .gap(px(7.))
                .child(inline_icon(model.agent.icon(), self.theme.dark))
                .child(
                    div()
                        .min_w_0()
                        .truncate()
                        .text_size(px(12.2))
                        .when(selected, |s| s.font_weight(FontWeight::SEMIBOLD))
                        .child(model.label.clone()),
                )
                .when(selected, |s| {
                    s.child(sized_glyph("switcher-check", p.accent(), false, 11.))
                })
                .when(!tag.is_empty(), |s| {
                    s.child(
                        div()
                            .truncate()
                            .text_size(px(9.8))
                            .text_color(p.tertiary())
                            .child(tag.to_owned()),
                    )
                })
                .on_click(cx.listener(move |v, _, _, cx| v.choose_row(n, Some(&expected), cx)));
            let help = match (favorite, zh) {
                (true, true) => "取消收藏",
                (true, false) => "Remove from favorites",
                (false, true) => "收藏此模型",
                (false, false) => "Add to favorites",
            };
            let favorite_button = div()
                .id(gpui::SharedString::from(format!("star-model-{key}")))
                .size(px(22.))
                .flex_shrink_0()
                .flex()
                .items_center()
                .justify_center()
                .deck_help(help)
                .child(
                    div()
                        .when(!favorite, |s| {
                            s.opacity(0.).group_hover("model-row", |s| s.opacity(1.))
                        })
                        .child(star(12., favorite, if favorite { p.amber() } else { p.tertiary() })),
                )
                .on_click(cx.listener(move |v, _, _, cx| v.star_model(&key, cx)));
            let row = div()
                .w_full()
                .h(px(34.))
                .rounded(px(7.))
                .flex()
                .items_center()
                .px(px(8.))
                .gap(px(7.))
                .when(selected, |s| s.bg(p.selected))
                .when(!selected, |s| s.group_hover("model-row", move |s| s.bg(p.hover)))
                .child(main)
                .when(model.command.is_none(), |s| s.child(favorite_button))
                .child(div().w(px(26.)).flex_shrink_0().when(n < 9, |s| {
                    s.child(
                        div()
                            .bg(p.pill())
                            .rounded(px(4.))
                            .py(px(1.5))
                            .text_center()
                            .font_weight(FontWeight::MEDIUM)
                            .text_size(px(9.8))
                            .text_color(p.tertiary())
                            .child(format!("Ctrl {}", n + 1)),
                    )
                }));
            // Each 34 pt surface owns half of each 2 pt gap. Hover survives
            // movement between the label, favorite button and adjacent rows.
            list = list.child(
                div().id(row_id).group("model-row").w_full().h(px(STEP)).py(px(1.)).child(row),
            );
        }
        if more > 0 {
            let label = match (view.more, zh) {
                (true, true) => "收起".to_owned(),
                (true, false) => "Show fewer".to_owned(),
                (false, true) => format!("显示更多（{more}）"),
                (false, false) => format!("Show {more} more"),
            };
            list = list.child(
                div()
                    .id("models-more")
                    .w_full()
                    .h(px(STEP))
                    .py(px(1.))
                    .group("models-more")
                    .child(
                        div()
                            .w_full()
                            .h(px(34.))
                            .rounded(px(7.))
                            .flex()
                            .items_center()
                            .px(px(10.))
                            .gap(px(6.))
                            .text_size(px(11.5))
                            .font_weight(FontWeight::MEDIUM)
                            .text_color(p.muted)
                            .group_hover("models-more", move |s| s.bg(p.hover))
                            .child(div().text_size(px(11.)).child(if view.more { "⌃" } else { "⌄" }))
                            .child(label),
                    )
                    .on_click(cx.listener(|v, _, _, cx| {
                        if let Some(m) = &mut v.pending.picker {
                            m.more = !m.more;
                            cx.notify();
                        }
                    })),
            );
        }
        div()
            .w(px(254.))
            .bg(p.canvas)
            .flex_shrink_0()
            .h_full()
            .border_l_1()
            .border_color(p.ink.opacity(0.08))
            .child(head)
            .child(list)
            .child(Self::rail(&view.scroll, RailAxis::Vertical, p, cx))
            .children(footer.map(|(_, element)| element))
            .into_any_element()
    }

    fn model_options(
        &self,
        p: Palette,
        t: &Tab,
        cx: &mut Context<Self>,
    ) -> (gpui::AnyElement, gpui::AnyElement) {
        let zh = self.language.is_chinese();
        let hosted = self.handoff_tab().is_none() && self.thread.snapshot.hosted.is_some();
        let locked = if zh {
            "当前 Agent 无法在运行时切换此模型"
        } else {
            "This model cannot be switched while the agent is running."
        };
        let options = &t.options;
        let m = options
            .selected(t.selected)
            .filter(|_| options.picked.is_some() || !self.pending.running.contains_key(&t.row.key));
        let switchable = m.is_some_and(|m| self.can_pick(m));
        let orchestrator = m.is_some_and(Model::orchestrator);
        let efforts = m.filter(|_| !orchestrator).map_or(&[][..], |m| m.efforts.as_slice());
        let key = t.row.key;
        let border = p.ink.opacity(0.08);
        let title = match (efforts.is_empty(), zh) {
            (_, true) if orchestrator => "编排配置",
            (_, false) if orchestrator => "Orchestration",
            (true, true) => "运行选项",
            (true, false) => "Options",
            (false, true) => "推理深度",
            _ => "Reasoning effort",
        };
        let head = div()
            .h(px(38.))
            .border_b_1()
            .border_color(border)
            .px(px(11.))
            .flex()
            .items_center()
            .gap(px(6.))
            .child(
                div()
                    .flex_shrink_0()
                    .text_size(px(11.5))
                    .font_weight(FontWeight::MEDIUM)
                    .text_color(p.muted)
                    .child(title),
            )
            .child(div().flex_1())
            .child(
                div()
                    .min_w_0()
                    .truncate()
                    .text_color(p.tertiary())
                    .text_size(px(10.5))
                    .child(m.map_or_else(|| t.selected.title.to_owned(), |m| m.label.clone())),
            );
        let mut body = div()
            .id("models-efforts")
            .h(px(LIST_HEIGHT))
            .overflow_y_scroll()
            .p(px(7.));
        if orchestrator {
            body = body.child(self.role_options(t, p, cx));
        } else if efforts.is_empty() {
            body = body.child(
                div()
                    .px(px(9.))
                    .py(px(8.))
                    .text_size(px(11.5))
                    .text_color(p.tertiary())
                    .child(match (hosted, zh) {
                        (true, true) => "此模型无额外推理档位",
                        (true, false) => "No additional reasoning levels for this model.",
                        (false, true) => "当前模型使用默认推理策略",
                        (false, false) => "This model uses default reasoning.",
                    }),
            );
        }
        let model_key = m.map(Model::key).unwrap_or_default();
        for level in efforts {
            let level = level.clone();
            let expected = model_key.clone();
            let on = options.effort.as_ref().is_some_and(|e| e.eq_ignore_ascii_case(&level));
            let default = m.and_then(|m| m.default_effort.as_ref())
                .is_some_and(|e| e.eq_ignore_ascii_case(&level));
            let help = if switchable { name(&level) } else { locked.to_owned() };
            let row_id = format!("models-effort-{expected}-{level}");
            body = body.child(
                div()
                    .id(gpui::SharedString::from(row_id))
                    .deck_help(help.clone())
                    .when(!switchable, |s| s.opacity(0.52))
                    .h(px(29.))
                    .mb(px(2.))
                    .px(px(9.))
                    .rounded(px(6.))
                    .flex()
                    .items_center()
                    .text_size(px(12.))
                    .when(on, |s| s.bg(p.selected).font_weight(FontWeight::SEMIBOLD))
                    .when(!on, |s| s.hover(move |s| s.bg(p.hover)))
                    .child(name(&level))
                    .child(div().flex_1())
                    .when(default && !on, |s| {
                        s.child(
                            div()
                                .text_size(px(10.))
                                .text_color(p.tertiary())
                                .child(if zh { "默认" } else { "Default" }),
                        )
                    })
                    .when(on, |s| {
                        s.child(sized_glyph("switcher-check", p.accent(), false, 12.))
                    })
                    .on_click(cx.listener(move |v, _, _, cx| {
                        if !switchable {
                            return;
                        }
                        if let Some(t) = v.pending.model_mut(key) {
                            if t.options.effort.as_ref().is_some_and(|e| e.eq_ignore_ascii_case(&level)) {
                                return;
                            }
                            if t.options
                                .selected(t.selected)
                                .is_some_and(|m| m.key() == expected && m.efforts.contains(&level))
                            {
                                t.options.effort = Some(level.clone());
                                if let Some(l) = v
                                    .pending
                                    .running
                                    .get_mut(&key)
                                    .filter(|_| v.pending.switches.staged.is_none())
                                {
                                    l.picked(false);
                                }
                                v.sync(cx);
                                cx.notify();
                            }
                        }
                    })),
            );
        }
        let right = div()
            .flex_1()
            .min_w_0()
            .h_full()
            .border_l_1()
            .border_color(border)
            .bg(p.sidebar.opacity(0.72))
            .child(head)
            .child(body);
        let mut foot = div()
            .h(px(44.))
            .w_full()
            .px(px(11.))
            .flex()
            .items_center()
            .bg(p.sidebar)
            .rounded_b(px(12.))
            .border_t_1()
            .border_color(border);
        let speed_enabled = self.handoff_tab().is_some()
            || !self.pending.running.contains_key(&key)
            || self.thread.snapshot.hosted.is_some();
        if let Some(model) = m.filter(|m| !m.speeds.is_empty()) {
            let mut bar = div()
                .flex()
                .gap(px(2.))
                .p(px(2.5))
                .bg(p.pill())
                .rounded(px(8.))
                .when(!speed_enabled, |s| s.opacity(0.55));
            let standard = if zh { "标准" } else { "Standard" };
            for (n, (id, title)) in std::iter::once((None, standard.to_string()))
                .chain(
                    model
                        .speeds
                        .iter()
                        .map(|(k, s)| (Some(k.clone()), s.clone())),
                )
                .enumerate()
            {
                let on = options.speed == id;
                let help = if !speed_enabled {
                    if zh { "仅 App Server 托管的 Codex 会话可切换速度" }
                    else { "Only App Server hosted Codex sessions can change speed." }
                } else if let Some(tier) = id.as_ref() {
                    model.speed_help.get(tier).unwrap_or(&title).as_str()
                } else if zh {
                    "标准速度"
                } else {
                    "Standard speed"
                }.to_owned();
                let expected = model_key.clone();
                let segment = format!("models-speed-{expected}-{}", id.as_deref().unwrap_or("default"));
                bar = bar.child(
                    div()
                        .id(gpui::SharedString::from(segment))
                        .deck_help(help.clone())
                        .h(px(23.))
                        .px(px(8.))
                        .flex()
                        .items_center()
                        .rounded(px(6.))
                        .text_size(px(10.8))
                        .font_weight(if on { FontWeight::SEMIBOLD } else { FontWeight::MEDIUM })
                        .text_color(if on { p.ink } else { p.tertiary() })
                        .when(on, |s| s.bg(p.selected))
                        .when(n > 0, |s| {
                            let color = if on { p.amber() } else { p.tertiary() };
                            s.child(
                                div().flex().items_center().mr(px(3.))
                                    .children((0..n).map(|_| bolt(color))),
                            )
                        })
                        .child(title)
                        .on_click(cx.listener(move |v, _, _, cx| {
                            if !speed_enabled {
                                return;
                            }
                            if let Some(t) = v.pending.model_mut(key) {
                                if t.options.selected(t.selected).is_some_and(|m| {
                                    m.key() == expected && id.as_ref().is_none_or(|id| {
                                        m.speeds.iter().any(|(s, _)| s == id)
                                    })
                                }) {
                                    t.options.speed = id.clone();
                                    if let Some(l) = v
                                        .pending
                                        .running
                                        .get_mut(&key)
                                        .filter(|_| v.pending.switches.staged.is_none())
                                    {
                                        l.choose_speed(id.clone());
                                    }
                                    cx.notify();
                                }
                            }
                        })),
                );
            }
            foot = foot.child(bar).child(div().flex_1());
        }
        if let Some(access) = self.permission_button(p, true, false, cx) {
            if m.is_none_or(|m| m.speeds.is_empty()) {
                foot = foot.child(div().flex_1());
            }
            foot = foot.child(access);
        }
        if let Some(notice) = self.model_notice(zh) {
            foot = foot.child(div().min_w_0().truncate().text_size(px(11.5)).text_color(p.muted).child(notice));
        } else if !switchable
            && m.is_some()
            && self.pending.running.contains_key(&key)
            && !options.failed
            && options.pending.is_none()
        {
            foot = foot.child(div().min_w_0().truncate().text_size(px(11.5)).text_color(p.muted).child(locked));
        }
        if options.failed {
            foot = foot.child(div().flex_1()).child(
                div().text_size(px(11.)).text_color(p.muted).child(if zh {
                    "无法刷新模型，请重试"
                } else {
                    "Could not refresh models. Try again."
                }),
            );
        }
        (right.into_any_element(), foot.into_any_element())
    }

    pub(in crate::workspace_view::deck) fn model_overlay(
        &mut self,
        p: Palette,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<gpui::AnyElement> {
        let menu_open = self.permission_menu_open();
        let view = self.pending.picker.as_mut()?;
        let closing = view.close.is_some();
        let progress = if self.motion == Motion::Off || crate::config::reduce_motion() {
            if closing {
                0.
            } else {
                1.
            }
        } else {
            view.progress()
        };
        if closing && progress <= 0. {
            self.pending.picker = None;
            return None;
        }
        if closing || progress < 1. {
            w.request_animation_frame();
        }
        let next = if !closing && !menu_open && w.is_window_active() {
            view.field.line.caret_phase().1
        } else {
            None
        };
        view.blink.schedule(next, cx);
        if view.last_query != view.search_field().text {
            view.last_query = view.search_field().text.clone();
            view.scroll.set_offset(Default::default());
        }
        let viewport = w.viewport_size();
        let anchor = view.anchor.map(|b| {
            (
                f32::from(b.right()),
                f32::from(b.top()),
                f32::from(b.bottom()),
            )
        });
        let (x, y, above) = placement(viewport.width.into(), viewport.height.into(), anchor);
        let view = self.pending.picker.as_ref()?;
        let t = self.model_tab()?;
        let Catalog::Ready(providers) = &t.catalog else {
            return None;
        };
        let rail = self.model_rail(p, view, t, providers, cx);
        let list = self.model_list(p, view, t, cx);
        let (right, foot) = self.model_options(p, t, cx);
        let shrink = (1. - progress) * 0.02;
        let shadow = gpui::BoxShadow {
            color: hsla(0., 0., 0., if self.theme.dark { 0.52 } else { 0.16 }),
            offset: gpui::point(px(0.), px(8.)),
            blur_radius: px(24.),
            spread_radius: px(0.),
        };
        let panel = div()
            .absolute()
            .left(px(x + WIDTH * shrink))
            .top(px(y + if above { HEIGHT * shrink } else { 0. }))
            .w(px(WIDTH * (1. - shrink)))
            .h(px(HEIGHT * (1. - shrink)))
            .opacity(progress)
            .rounded(px(13.))
            .bg(p.raised())
            .overflow_hidden()
            .shadow(vec![shadow])
            .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation())
            .child(
                div()
                    .flex()
                    .w_full()
                    .h(px(320. - HEIGHT * shrink))
                    .child(rail)
                    .child(list)
                    .child(right),
            )
            .child(foot)
            .child(
                div()
                    .absolute()
                    .inset_0()
                    .border_1()
                    .border_color(p.strong_border())
                    .rounded(px(13.)),
            );
        Some(transition::layer(
            div()
                .id("model-scrim")
                .absolute()
                .inset_0()
                .occlude()
                .on_mouse_down(
                    MouseButton::Left,
                    cx.listener(|v, _, _, cx| {
                        v.hide_models(cx);
                        cx.stop_propagation();
                    }),
                )
                .on_mouse_down(
                    MouseButton::Right,
                    cx.listener(|v, _, _, cx| {
                        v.hide_models(cx);
                        cx.stop_propagation();
                    }),
                )
                .child(panel),
            !closing,
        ))
    }
}
fn placement(w: f32, h: f32, anchor: Option<(f32, f32, f32)>) -> (f32, f32, bool) {
    let (right, top, bottom) = anchor.unwrap_or((w - 20., h - 72., h - 44.));
    let above = top >= HEIGHT + 16.;
    let y = if above {
        top - HEIGHT - 8.
    } else {
        bottom + 8.
    };
    (
        (right - WIDTH).clamp(8., (w - WIDTH - 8.).max(8.)),
        y.clamp(8., (h - HEIGHT - 8.).max(8.)),
        above,
    )
}

#[cfg(any(test, all(windows, debug_assertions, feature = "visual-tests")))]
pub(super) fn sample() -> Vec<Model> {
    let models = catalog(&json!({"agents":[
        {"id":"claude","installed":true,"models":[{"id":"sonnet","label":"Sonnet","efforts":["low","medium","high"],"is_default":true,"default_effort":"medium"},{"id":"opus","label":"Opus","description":"长文分析"}]},
        {"id":"codex","installed":true,"models":[
            {"id":"astra","label":"GPT-6-Astra","is_default":true,"efforts":["low","medium","high","xhigh"],"default_effort":"medium","speeds":[{"id":"priority","name":"Fast"}]},
            {"id":"codex","label":"GPT-5.4","efforts":["low","medium","high","xhigh"],"default_effort":"high","speeds":[{"id":"priority","name":"Fast"}]},
            {"id":"compact","label":"GPT-5.4 Mini","efforts":["low","high"]},
            {"id":"legacy","label":"GPT-5.2","hidden":true}]},
        {"id":"traex","installed":true},{"id":"agy","installed":true},{"id":"cursor","installed":true}
    ]}));
    models
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl Agents {
    pub(in crate::workspace_view) fn model_state(
        &self,
        w: &Window,
    ) -> Option<(String, String, f32, f32, Value, usize)> {
        let t = self.model_tab()?;
        let view = self.pending.picker.as_ref()?;
        let b = view.anchor?;
        let (x, y, _) = placement(
            w.viewport_size().width.into(),
            w.viewport_size().height.into(),
            Some((b.right().into(), b.top().into(), b.bottom().into())),
        );
        let mut params = json!({});
        t.options.apply(t.selected, &mut params);
        Some((
            view.field.text.clone(),
            t.selected.id.to_owned(),
            x,
            y,
            params,
            view.starred.len(),
        ))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn params(o: &Options, p: Preset) -> Value {
        let mut v = json!({});
        o.apply(p, &mut v);
        v
    }
    #[test]
    fn effort_and_tier_follow_only_compatible_selections() {
        let mut a = Options::default();
        a.replace(sample(), PRESETS[1]);
        assert_eq!(
            params(&a, PRESETS[1]),
            json!({"model":"astra","effort":"medium"})
        );
        a.speed = Some("priority".into());
        a.effort = Some("xhigh".into());
        a.choose(4, true);
        assert_eq!(
            params(&a, PRESETS[1]),
            json!({"model":"codex","effort":"xhigh","speed":"priority","fast_mode":true})
        );
        a.choose(5, true);
        assert_eq!(
            params(&a, PRESETS[1]),
            json!({"model":"compact","effort":"low"})
        );
        a.choose(0, false);
        assert_eq!(params(&a, PRESETS[0]), json!({"effort":"medium"}));
        assert_eq!(params(&Options::default(), PRESETS[1]), json!({}));
    }
    #[test]
    fn refresh_keeps_ids_and_drops_stale_levels() {
        let mut o = Options::default();
        let a = PRESETS[1];
        o.replace(sample(), a);
        o.choose(4, true);
        o.speed = Some("priority".into());
        let mut models = sample();
        models.reverse();
        o.replace(models, a);
        assert_eq!(params(&o, a)["model"], "codex");
        o.replace(
            vec![Model::from_wire(
                a,
                &json!({"id":"codex","efforts":["high"]}),
            )],
            a,
        );
        assert_eq!(params(&o, a), json!({"model":"codex","effort":"high"}));
    }
    #[test]
    fn host_catalog_handles_empty_hidden_and_unsupported_options() {
        for (agent, id, expected) in [
            (PRESETS[3], "gemini-high", json!({"model":"gemini-high"})),
            (PRESETS[4], "cursor", json!({"model":"cursor"})),
            (PRESETS[1], "test", json!({"model":"test"})),
        ] {
            let mut o = Options::default();
            o.replace(
                vec![Model::from_wire(
                    agent,
                    &json!({"id":id,"efforts":["unknown"]}),
                )],
                agent,
            );
            assert_eq!(params(&o, agent), expected);
        }
        let models = catalog(
            &json!({"agents":[{"id":"codex","installed":false,"models":[{"id":"secret"}]},{"id":"claude","installed":true}]}),
        );
        assert_eq!(models.len(), 1);
        assert!(models[0].id.is_empty());
    }
    #[test]
    fn provider_changes_keep_global_search_and_freeze_favorite_order_until_leaving() {
        let models = sample();
        let codex = PRESETS[1];
        let mut picker = Picker::for_provider(codex, Favorites::new());
        let key = models[4].key();
        picker.starred.insert(key.clone());
        picker.more = true;
        picker.browse(Some(codex));
        assert!(picker.more);
        assert_eq!(picker.row_at(&models, 1, Some(&key)).unwrap().id, "codex");
        picker.field.text = "  长文 ".into();
        picker.browse(None);
        assert!(!picker.more);
        assert_eq!(picker.row_at(&models, 0, None).unwrap().id, "opus");
        assert!(picker.row_at(&models, 1, None).is_none());
        picker.field.text.clear();
        assert_eq!(picker.rows(&models), (vec![4], 0));
        picker.browse(Some(codex));
        assert_eq!(picker.rows(&models), (vec![4, 3, 5], 1));
        picker.starred.clear();
        assert_eq!(picker.rows(&models), (vec![4, 3, 5], 1));
        picker.browse(None);
        assert_eq!(picker.rows(&models), (vec![], 0));
    }

    #[test]
    fn refreshed_rows_reject_stale_pointer_targets_but_keep_current_shortcuts() {
        let mut models = sample();
        let mut picker = Picker::for_provider(PRESETS[1], Favorites::new());
        let pressed = picker.row_at(&models, 1, None).unwrap().key();
        models.swap(3, 4);
        assert!(picker.row_at(&models, 1, Some(&pressed)).is_none());
        assert_eq!(picker.row_at(&models, 1, None).unwrap().id, "astra");
        models.retain(|m| m.hidden);
        assert_eq!(picker.rows(&models), (vec![], 1));
        picker.more = true;
        assert_eq!(picker.row_at(&models, 0, None).unwrap().id, "legacy");
        picker.field.text = "missing".into();
        assert_eq!(picker.rows(&models), (vec![], 0));
        picker.field.text.clear();
        assert!(picker.row_at(&models, 0, None).is_some());
    }

    #[test]
    fn catalog_preserves_effort_across_case_changes_and_first_tier_description() {
        let agent = PRESETS[1];
        let model = Model::from_wire(agent, &json!({
            "id": "astra", "efforts": ["Low", "XHigh"], "default_effort": "low",
            "speeds": [
                {"id": "default", "description": "ignore"},
                {"id": "priority", "description": " Faster responses "},
                {"id": "priority", "description": "duplicate"}
            ]
        }));
        assert_eq!(model.speed_help.len(), 1);
        assert_eq!(model.speed_help["priority"], "Faster responses");
        assert_eq!(model.speeds, vec![("priority".to_owned(), "Fast".to_owned())]);
        let mut options = Options::default();
        options.replace(sample(), agent);
        options.effort = Some("xhigh".into());
        options.replace(vec![model], agent);
        assert_eq!(options.effort.as_deref(), Some("XHigh"));
        assert_eq!(name("XHigh"), "Extra High");
        assert_eq!(params(&options, agent)["effort"], "xhigh");
    }

    #[test]
    fn anchored_panel_stays_inside_viewport() {
        assert_eq!(
            placement(1200., 860., Some((900., 379., 407.))),
            (372., 415., false)
        );
        assert_eq!(
            placement(1200., 860., Some((900., 380., 408.))),
            (372., 8., true)
        );
        assert_eq!(
            placement(1380., 860., Some((1100., 810., 838.))),
            (572., 438., true)
        );
        assert_eq!(
            placement(960., 620., Some((330., 28., 56.))),
            (8., 64., false)
        );
        assert_eq!(
            placement(960., 620., Some((970., 600., 628.))),
            (424., 228., true)
        );
    }
}
