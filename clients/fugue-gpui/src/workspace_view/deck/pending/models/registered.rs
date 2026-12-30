//! The host owns command IDs. Keep every list and pending probe with its tab.
//! A normal catalog refresh must never replace an explicitly chosen command.
use super::*;
use crate::server_settings::commands::{Item, Registry, FEATURE};

#[derive(Clone, Debug)]
pub(super) struct Command {
    id: String,
    pub(super) name: String,
}
#[derive(Clone, PartialEq, Eq, Default)]
enum State {
    #[default]
    Idle,
    Loading(Uuid),
    Listed,
    Manual,
    Failed(String),
}
#[derive(Clone)]
pub(super) struct Source {
    item: Item,
    agent: Preset,
    state: State,
}
#[derive(Clone, Default)]
pub(super) struct Directory {
    pub(super) picked: Option<String>,
    pub(super) name: Option<String>,
    pub(super) running: Option<String>,
    items: Vec<Source>,
    ticket: Option<Uuid>,
    revision: Option<u64>,
    unavailable: bool,
}
impl Directory {
    fn source(&self, id: &str) -> Option<&Source> {
        self.items.iter().find(|s| s.item.id == id)
    }
}
impl Model {
    pub(super) fn command_id(&self) -> Option<&str> {
        self.command.as_ref().map(|c| c.id.as_str())
    }
}
impl Source {
    fn model(&self, data: &Value) -> Model {
        let mut m = Model::from_wire(self.agent, data);
        m.command = Some(Command {
            id: self.item.id.clone(),
            name: self.item.display_name.clone(),
        });
        m
    }
    fn decode(&self, reply: &Value) -> (State, Vec<Model>) {
        if reply["id"] != self.item.id
            || reply["agent"] != self.item.agent
            || reply["command"] != self.item.command
        {
            return (State::Failed(String::new()), Vec::new());
        }
        let mut rows: Vec<Model> = Vec::new();
        if reply["models_state"] == "ok" {
            for raw in array(&reply["models"]) {
                let model = self.model(raw);
                if !model.id.is_empty() && !rows.iter().any(|r| r.id == model.id) {
                    rows.push(model);
                }
            }
        } else if reply["models_error"] != "agent_command_no_models" {
            return (State::Failed(text(&reply["message"]).to_owned()), rows);
        }
        (
            if rows.is_empty() {
                State::Manual
            } else {
                State::Listed
            },
            rows,
        )
    }
}
impl Tab {
    pub(in crate::workspace_view::deck::pending) fn commands_changed(&self) -> bool {
        self.options.commands.revision.is_some_and(|revision| {
            self.target()
                .is_some_and(|client| client.command_revision() != revision)
        })
    }
    pub(super) fn has_providers(&self) -> bool {
        matches!(&self.catalog, Catalog::Ready(a) if !a.is_empty() || self.options.has_commands() || self.options.on_command())
    }
}
impl Options {
    pub(in crate::workspace_view::deck::pending) fn has_commands(&self) -> bool {
        !self.commands.items.is_empty()
    }
    pub(in crate::workspace_view::deck::pending) fn on_command(&self) -> bool {
        self.commands.picked.is_some()
    }
    pub(in crate::workspace_view::deck::pending) fn launchable(
        &self,
        agent: Preset,
        installed: &[Preset],
    ) -> bool {
        let Some(id) = &self.commands.picked else {
            return installed.contains(&agent);
        };
        !self.commands.unavailable
            && self.commands.source(id).is_some_and(|s| {
                s.agent == agent && matches!(s.state, State::Listed | State::Manual)
            })
            && self.selected(agent).is_some()
    }
    pub(super) fn can_browse_model(&self, m: &Model) -> bool {
        m.command_id().is_none_or(|id| {
            !self.commands.unavailable
                && self.commands.source(id).is_some_and(|s| {
                    s.agent == m.agent && matches!(s.state, State::Listed | State::Manual)
                })
        })
    }
    pub(super) fn command_index(&self) -> Option<usize> {
        let id = self.commands.picked.as_ref()?;
        self.commands.items.iter().position(|s| &s.item.id == id)
    }
    fn update_commands(&mut self, registry: Registry) {
        let dir = &mut self.commands;
        let mut valid = std::collections::HashSet::new();
        let mut items = Vec::new();
        for item in registry.commands {
            if item.id.is_empty() || dir.running.as_ref().is_some_and(|id| *id != item.id) {
                continue;
            }
            let Some(agent) = PRESETS.into_iter().find(|a| a.id == item.agent) else {
                continue;
            };
            let mut state = State::Idle;
            if let Some(old) = dir.source(&item.id).filter(|s| {
                s.agent == agent
                    && s.item.command == item.command
                    && s.item.config_dir == item.config_dir
            }) {
                state = old.state.clone();
                valid.insert(item.id.clone());
            }
            if dir.picked.as_ref() == Some(&item.id) {
                dir.name = Some(item.display_name.clone());
            }
            items.push(Source { item, agent, state });
        }
        dir.items = items;
        self.models.retain_mut(|m| {
            let Some(c) = &mut m.command else { return true };
            if !valid.contains(&c.id) {
                return false;
            }
            c.name
                .clone_from(&dir.source(&c.id).unwrap().item.display_name);
            true
        });
        if dir.picked.as_ref().is_some_and(|id| !valid.contains(id)) {
            self.picked = None;
            self.effort = None;
            self.speed = None;
        }
    }
    fn finish_probe(&mut self, id: &str, ticket: Uuid, reply: &Value) -> bool {
        let Some(source) = self
            .commands
            .items
            .iter_mut()
            .find(|s| s.item.id == id && s.state == State::Loading(ticket))
        else {
            return false;
        };
        let (state, models) = source.decode(reply);
        source.state = state;
        self.models.retain(|m| m.command_id() != Some(id));
        self.models.extend(models);
        if self.commands.picked.as_deref() == Some(id) {
            if let Some(i) = self
                .models
                .iter()
                .position(|m| self.picked.as_ref() == Some(&m.key()))
            {
                self.choose(i, true);
            } else {
                self.picked = None;
                self.effort = None;
                self.speed = None;
            }
        }
        true
    }
}
impl Picker {
    pub(super) fn search_field(&self) -> &Draft {
        if self.manual {
            &self.spare
        } else {
            &self.field
        }
    }
    fn manual_field(&self) -> &Draft {
        if self.manual {
            &self.field
        } else {
            &self.spare
        }
    }
    pub(super) fn focus_manual(&mut self, manual: bool) {
        if self.manual == manual {
            return;
        }
        self.field.line.blur();
        std::mem::swap(&mut self.field, &mut self.spare);
        self.manual = manual;
        self.field.line.focus(&self.field.text, false);
    }
}
impl Agents {
    // The Deck and Settings windows can be open together. Observe each host
    // separately and only read the list again after a settings notification.
    pub(in crate::workspace_view::deck) fn sync_commands(&mut self, cx: &mut Context<Self>) {
        let Some(tab) = self.model_tab() else { return };
        if tab.commands_changed() {
            self.refresh_commands(tab.row.key, cx);
        }
    }
    pub(in crate::workspace_view::deck::pending) fn refresh_commands(
        &mut self,
        key: Key,
        cx: &mut Context<Self>,
    ) {
        let running = self.pending.running.contains_key(&key);
        let Some(tab) = self.pending.model_mut(key) else {
            return;
        };
        if tab.options.commands.ticket.is_some()
            || running && tab.options.commands.running.is_none()
        {
            return;
        }
        let Some(client) = tab.target() else { return };
        let ticket = Uuid::new_v4();
        let revision = client.command_revision();
        tab.options.commands.ticket = Some(ticket);
        let worker = crate::remote::runtime().spawn(async move {
            if !client
                .settings_features()
                .await
                .ok()?
                .iter()
                .any(|f| f == FEATURE)
            {
                return Some(Registry::default());
            }
            let raw = client
                .call_rpc_async("agent.commands.list", json!({}))
                .await
                .ok()?;
            serde_json::from_value::<Registry>(raw).ok()
        });
        cx.spawn(async move |weak, cx| {
            let result = worker.await.ok().flatten();
            let _ = weak.update(cx, |v, cx| {
                let Some(t) = v.pending.model_mut(key) else {
                    return;
                };
                if t.options.commands.ticket != Some(ticket) {
                    return;
                }
                t.options.commands.ticket = None;
                t.options.commands.revision = Some(revision);
                if t.commands_changed() {
                    v.refresh_commands(key, cx);
                    return;
                }
                t.options.commands.unavailable = result.is_none();
                if let Some(registry) = result {
                    t.options.update_commands(registry);
                }
                if t.options.commands.unavailable {
                    cx.notify();
                    return;
                }
                if v.selection == Some(key) {
                    if let Some(id) = v
                        .pending
                        .picker
                        .as_ref()
                        .filter(|p| p.close.is_none())
                        .and_then(|p| p.command.clone())
                    {
                        v.browse_command(id, false, cx);
                    }
                }
                cx.notify();
            });
        })
        .detach();
    }
    pub(super) fn browse_command(&mut self, id: String, refresh: bool, cx: &mut Context<Self>) {
        if let Some(t) = self.model_tab().filter(|t| t.options.commands.unavailable) {
            self.refresh_commands(t.row.key, cx);
            return;
        }
        let Some(key) = self.model_tab().map(|t| t.row.key) else {
            return;
        };
        let Some(s) = self
            .model_tab()
            .and_then(|t| t.options.commands.source(&id))
        else {
            return;
        };
        let agent = s.agent;
        let probe = !matches!(s.state, State::Loading(_)) && (refresh || s.state == State::Idle);
        let Some(view) = self.pending.picker.as_mut() else {
            return;
        };
        if view.command.as_ref() != Some(&id) {
            view.browse(Some(agent));
            view.command = Some(id.clone());
            view.scroll.set_offset(Default::default());
        }
        cx.notify();
        if !probe {
            return;
        }
        view.focus_manual(false);
        let Some(t) = self.pending.model_mut(key) else {
            return;
        };
        let Some(client) = t.target() else { return };
        let Some(s) = t
            .options
            .commands
            .items
            .iter_mut()
            .find(|s| s.item.id == id)
        else {
            return;
        };
        let ticket = Uuid::new_v4();
        s.state = State::Loading(ticket);
        let query = json!({"id":id,"refresh":refresh});
        let worker = crate::remote::runtime().spawn(async move {
            client
                .call_rpc_async("agent.commands.models", query)
                .await
                .ok()
        });
        cx.spawn(async move |weak, cx| {
            let reply = worker.await.ok().flatten().unwrap_or_default();
            let _ = weak.update(cx, |v, cx| {
                let Some(t) = v.pending.model_mut(key) else {
                    return;
                };
                if t.options.finish_probe(&id, ticket, &reply) {
                    v.align_running(key);
                    cx.notify();
                }
            });
        })
        .detach();
    }
    pub(super) fn use_manual(&mut self, default: bool, cx: &mut Context<Self>) {
        let Some(view) = &self.pending.picker else {
            return;
        };
        let Some(id) = view.command.clone() else {
            return;
        };
        let value = if default {
            ""
        } else {
            view.manual_field().text.trim()
        };
        if !default && value.is_empty() || value.chars().any(char::is_control) {
            return;
        }
        let Some(t) = self.model_tab() else { return };
        let Some(s) = t
            .options
            .commands
            .source(&id)
            .filter(|s| s.state == State::Manual)
        else {
            return;
        };
        let label = if default {
            if self.language.is_chinese() {
                "默认"
            } else {
                "Default"
            }
        } else {
            value
        };
        let m = s.model(&json!({"id":value,"label":label}));
        if !self.can_pick(&m) || default && self.pending.running.contains_key(&t.row.key) {
            return;
        }
        let key = t.row.key;
        let Some(t) = self.pending.model_mut(key) else {
            return;
        };
        t.options.models.retain(|m| m.command_id() != Some(&id));
        t.options.models.push(m.clone());
        self.choose_model(m, cx);
    }
}

impl Options {
    fn shown(&self, view: &Picker) -> Option<&Source> {
        if self.commands.unavailable {
            return None;
        }
        self.commands.source(view.command.as_deref()?)
    }
    pub(super) fn loading(&self, view: &Picker) -> bool {
        if view.command.is_none() {
            return self.pending.is_some();
        }
        self.shown(view)
            .map_or(self.commands.ticket.is_some(), |s| {
                matches!(s.state, State::Loading(_) | State::Idle)
            })
    }
    pub(super) fn failed_for(&self, view: &Picker) -> bool {
        if view.command.is_none() {
            return self.failed;
        }
        self.shown(view)
            .is_none_or(|s| matches!(s.state, State::Failed(_) | State::Manual))
    }
    pub(super) fn show_placeholder(&self, view: &Picker) -> bool {
        view.command.is_some() && self.shown(view).is_none_or(|s| s.state != State::Listed)
    }
}

impl Agents {
    pub(super) fn command_rail(
        &self,
        view: &Picker,
        t: &Tab,
        p: Palette,
        cx: &mut Context<Self>,
    ) -> Option<gpui::Div> {
        let items = &t.options.commands.items;
        if items.is_empty() {
            return None;
        }
        let theme = self.theme;
        let mut group = div()
            .w_full()
            .child(div().mx(px(11.)).my(px(5.)).h(px(1.)).bg(p.card_border()));
        for (i, s) in items.iter().enumerate() {
            let id = s.item.id.clone();
            let on = view.command.as_ref() == Some(&id);
            let title = if self.language.is_chinese() {
                format!(
                    "{}\n你登记的命令，用的是 {}",
                    s.item.display_name,
                    s.agent.short()
                )
            } else {
                format!(
                    "{}\nRegistered command for {}",
                    s.item.display_name,
                    s.agent.short()
                )
            };
            let tile = crate::program::command_tile(
                s.agent.icon(),
                theme.dark,
                &s.item.display_name,
                22.,
                p.ink,
                p.sidebar,
            );
            group = group.child(
                div()
                    .id(("command-rail", i))
                    .relative()
                    .ml(px(2.))
                    .mb(px(5.))
                    .w(px(42.))
                    .h(px(32.))
                    .deck_help(title.clone())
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
                            .child(tile),
                    )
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
                    .on_click(
                        cx.listener(move |v, _, _, cx| v.browse_command(id.clone(), false, cx)),
                    ),
            );
        }
        Some(group)
    }

    pub(super) fn command_placeholder(
        &self,
        p: Palette,
        view: &Picker,
        t: &Tab,
        cx: &mut Context<Self>,
    ) -> gpui::Div {
        let zh = self.language.is_chinese();
        let o = &t.options;
        let source = o.shown(view);
        let id = view.command.clone().unwrap();
        let name = source
            .map(|s| s.item.display_name.as_str())
            .or(o.commands.name.as_deref())
            .unwrap_or("");
        let body = div()
            .size_full()
            .flex()
            .flex_col()
            .px(px(12.))
            .gap(px(11.))
            .items_center()
            .justify_center()
            .text_color(p.tertiary())
            .text_size(px(12.))
            .text_center();
        if o.loading(view) {
            return body
                .child(empty::progress_wheel(
                    view.since,
                    p.tertiary(),
                    self.motion,
                    14.,
                ))
                .child(if zh {
                    format!("正在用 {name} 查模型…")
                } else {
                    format!("Loading models for {name}…")
                });
        }
        let manual = source.is_some_and(|s| s.state == State::Manual);
        let message = match source.map(|s| &s.state) {
            Some(State::Manual) => {
                if zh {
                    "命令没有返回模型列表。可以用它自己的默认模型，或者直接填模型名。"
                } else {
                    "The command returned no models. Use its default or enter a model name."
                }
            }
            Some(State::Failed(message)) if !message.is_empty() => message.as_str(),
            None if o.commands.unavailable => {
                if zh {
                    "无法读取主机的命令列表。"
                } else {
                    "Could not load the host’s commands."
                }
            }
            None => {
                if zh {
                    "这个命令已不在登记列表中。"
                } else {
                    "This command is no longer registered."
                }
            }
            _ => {
                if zh {
                    "无法查询此命令的模型。"
                } else {
                    "Could not query this command."
                }
            }
        };
        let button = |key: &'static str, label: &'static str, primary: bool| {
            div()
                .id(key)
                .rounded(px(7.))
                .h(px(26.))
                .px(px(8.))
                .flex()
                .flex_shrink_0()
                .items_center()
                .justify_center()
                .text_size(px(11.5))
                .font_weight(FontWeight::MEDIUM)
                .when(primary, |s| {
                    s.bg(p.accent())
                        .text_color(gpui::white())
                        .hover(move |s| s.opacity(0.86))
                })
                .when(!primary, |s| {
                    s.bg(p.pill())
                        .text_color(p.ink)
                        .hover(move |s| s.bg(p.hover))
                })
                .child(label)
        };
        let key = t.row.key;
        let buttons = div()
            .flex()
            .gap(px(7.))
            .items_center()
            .child(
                button(
                    "command-retry",
                    if zh { "再查一次" } else { "Retry" },
                    false,
                )
                .on_click(cx.listener(move |v, _, _, cx| {
                    if v.model_tab()
                        .is_some_and(|t| t.options.commands.source(&id).is_none())
                    {
                        v.refresh_commands(key, cx);
                    } else {
                        v.browse_command(id.clone(), true, cx);
                    }
                })),
            )
            .when(manual && !self.pending.running.contains_key(&key), |s| {
                s.child(
                    button(
                        "command-default",
                        if zh { "用默认模型" } else { "Use default" },
                        true,
                    )
                    .on_click(cx.listener(|v, _, _, cx| v.use_manual(true, cx))),
                )
            })
            .when(!manual && key.host.is_none(), |s| {
                s.child(
                    button(
                        "command-settings",
                        if zh {
                            "打开设置…"
                        } else {
                            "Open Settings…"
                        },
                        false,
                    )
                    .on_click(cx.listener(|v, _, w, cx| {
                        v.hide_models(cx);
                        server_window::show_agents_page(
                            w,
                            Some(server_window::Jump::AgentCommands),
                            cx,
                        );
                    })),
                )
            });
        let body = body
            .child(
                div()
                    .max_w_full()
                    .truncate()
                    .text_color(p.ink)
                    .text_size(px(12.5))
                    .font_weight(FontWeight::SEMIBOLD)
                    .child(if zh {
                        format!("没有查到 {name} 的模型")
                    } else {
                        format!("No models for {name}")
                    }),
            )
            .child(div().w_full().child(message.to_owned()))
            .child(buttons);
        if !manual {
            return body;
        }
        let d = view.manual_field();
        let mut theme = self.theme;
        theme.foreground = p.ink;
        theme.secondary = p.tertiary();
        theme.accent_solid = p.accent();
        let editing = view.manual && view.close.is_none() && !self.permission_menu_open();
        let focus = self.focus.clone();
        let target = cx.entity();
        let input = div()
            .relative()
            .w(px(139.))
            .min_w_0()
            .h(px(26.))
            .px(px(8.))
            .flex()
            .items_center()
            .cursor_text()
            .rounded(px(7.))
            .bg(p.canvas)
            .border_1()
            .border_color(if editing {
                p.accent()
            } else {
                p.strong_border()
            })
            .child(d.line.field(
                &d.text,
                if zh { "模型名" } else { "Model name" },
                editing,
                false,
                false,
                12.,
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
                        m.focus_manual(true);
                        m.field.line.down(&m.field.text, e);
                        cx.notify();
                    }
                }),
            );
        body.child(
            div().flex().items_center().gap(px(7.)).child(input).child(
                button("command-use", if zh { "使用" } else { "Use" }, false)
                    .on_click(cx.listener(|v, _, _, cx| v.use_manual(false, cx))),
            ),
        )
    }
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl Agents {
    pub(in crate::workspace_view) fn sample_command(
        &mut self,
        manual: bool,
        cx: &mut Context<Self>,
    ) {
        let t = self.pending.tab_mut(self.selection.unwrap()).unwrap();
        assert!(t.client.upgrade().is_none());
        let mut raw = json!({"id":"work","agent":"codex","command":"codex-work","display_name":"Work",
            "models_state":"ok","models":[{"id":"sample-1","label":"Project model","efforts":["medium","high"],"default_effort":"medium"}]});
        t.options.update_commands(Registry {
            commands: vec![serde_json::from_value(raw.clone()).unwrap()],
            ..Default::default()
        });
        let ticket = Uuid::new_v4();
        t.options.commands.items[0].state = State::Loading(ticket);
        if manual {
            raw["models"] = json!([]);
        }
        assert!(t.options.finish_probe("work", ticket, &raw));
        cx.notify();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn item(id: &str) -> Item {
        Item {
            id: id.into(),
            command: format!("codex-{id}"),
            display_name: format!("Project {id}"),
            agent: "codex".into(),
            ..Default::default()
        }
    }
    fn registry() -> Registry {
        Registry {
            commands: vec![item("a"), item("b")],
            ..Default::default()
        }
    }
    fn reply() -> Value {
        json!({"id":"a","agent":"codex","command":"codex-a","models_state":"ok",
        "models":[{"id":"shared","efforts":["low","high"],"default_effort":"low"},{"id":"shared"}]})
    }
    #[test]
    fn identical_model_ids_keep_command_effort_and_launch_separate() {
        let mut o = Options::default();
        let agent = PRESETS[1];
        let usual = Model::from_wire(
            agent,
            &json!({"id":"shared","efforts":["low","high"],"default_effort":"high"}),
        );
        o.replace(vec![usual.clone()], agent);
        o.update_commands(registry());
        let ticket = Uuid::new_v4();
        o.commands.items[0].state = State::Loading(ticket);
        assert!(o.finish_probe("a", ticket, &reply()));
        assert_eq!(o.models.len(), 2);
        assert_ne!(o.models[0].key(), o.models[1].key());
        assert_eq!(o.effort.as_deref(), Some("high"));
        o.choose(1, true);
        o.replace(vec![usual.clone()], agent);
        assert!(o.launchable(agent, &[]));
        let mut params = json!({});
        o.apply(agent, &mut params);
        assert_eq!(params["command_id"], "a");
        assert_eq!(params["model"], "shared");
        assert_eq!(params["effort"], "low");
        assert!(params.get("command").is_none());
        let mut picker = Picker::for_provider(agent, [usual.key()].into_iter().collect());
        assert_eq!(picker.rows(&o.models).0, vec![0]);
        picker.command = Some("a".into());
        assert_eq!(picker.rows(&o.models).0, vec![1]);
        picker.browse(None);
        assert_eq!(picker.rows(&o.models).0, vec![0]);
        picker.field.text = "project a".into();
        assert_eq!(picker.rows(&o.models).0, vec![1]);
        o.update_commands(Registry::default());
        assert!(!o.launchable(agent, &[agent]));
        assert!(o.selected(agent).is_none());
        o.choose(0, true);
        assert!(!o.on_command());
        assert_eq!(o.effort.as_deref(), Some("high"));
    }

    #[test]
    fn replacing_a_command_invalidates_its_outstanding_probe() {
        let mut o = Options::default();
        o.commands.running = Some("a".into());
        o.commands.picked = Some("a".into());
        o.replace(
            vec![Model::fallback(PRESETS[1]), Model::fallback(PRESETS[0])],
            PRESETS[1],
        );
        assert!(o.models.iter().all(|m| m.agent != PRESETS[1]));
        o.update_commands(registry());
        assert_eq!(o.commands.items.len(), 1);
        let ticket = Uuid::new_v4();
        o.commands.items[0].state = State::Loading(ticket);
        let mut changed = registry();
        changed.commands[0].command = "another-profile".into();
        o.update_commands(changed);
        assert!(!o.finish_probe("a", ticket, &reply()));
        assert!(o.models.iter().all(|m| m.command.is_none()));
    }

    #[test]
    fn only_no_models_offers_manual_entry_and_default_sends_no_model() {
        let mut o = Options::default();
        o.update_commands(registry());
        let s = &mut o.commands.items[0];
        let mut raw = reply();
        raw["models_state"] = json!("failed");
        raw["models_error"] = json!("agent_command_wrong_agent");
        assert!(matches!(s.decode(&raw).0, State::Failed(_)));
        raw["models_error"] = json!("agent_command_no_models");
        s.state = s.decode(&raw).0;
        assert!(s.state == State::Manual);
        o.models.push(s.model(&json!({"id":"","label":"Default"})));
        o.choose(0, false);
        let mut params = json!({});
        o.apply(PRESETS[1], &mut params);
        assert_eq!(params["command_id"], "a");
        assert!(params.get("model").is_none());
    }
}
