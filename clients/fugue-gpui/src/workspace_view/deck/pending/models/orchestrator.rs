//! Antigravity role choices follow DeckModelCatalog. A running tab stores
//! its preferences locally. Only a launch or handoff accepts --settings.
use super::*;

#[derive(Clone, Copy, PartialEq)]
enum Role {
    Planner,
    Executor,
}

impl Role {
    fn preferred(self) -> [&'static str; 3] {
        match self {
            Self::Planner => ["gemini-4-neon", "gemini-4-carbon", "claude-opus-5-5"],
            Self::Executor => ["gemini-4-hydrogen", "gemini-4-neon", "claude-sonnet-5-5"],
        }
    }

    fn candidates(self, models: &[Model]) -> Vec<&Model> {
        let available: Vec<_> = models
            .iter()
            .filter(|m| m.command.is_none() && m.agent.id == "agy" && !m.id.is_empty() && !m.orchestrator())
            .collect();
        let mut result = Vec::new();
        for id in self.preferred() {
            if let Some(&m) = available.iter().find(|m| m.id.eq_ignore_ascii_case(id)) {
                result.push(m);
            }
        }
        let keywords: &[&str] = match self {
            Self::Planner => &["argon", "opus", "pro"],
            Self::Executor => &["flash", "sonnet"],
        };
        for &m in &available {
            let id = m.id.to_ascii_lowercase();
            if !m.efforts.is_empty()
                && keywords.iter().any(|k| id.contains(k))
                && !result.iter().any(|old| old.id.eq_ignore_ascii_case(&id))
            {
                result.push(m);
            }
        }
        if result.is_empty() {
            result.extend(available.iter().copied().filter(|m| !m.efforts.is_empty()));
            if result.is_empty() {
                return available;
            }
        }
        result
    }
}

impl Model {
    pub(super) fn orchestrator(&self) -> bool {
        self.command.is_none() && self.agent.id == "agy" && self.id.to_ascii_lowercase().contains("orchestrator")
    }
}

fn tag(s: &str) -> String {
    match s.to_ascii_lowercase().as_str() {
        "xhigh" | "extra" | "extra high" => "XHigh".into(),
        "med" => "Medium".into(),
        other => name(other),
    }
}

pub(super) fn supports_effort(id: &str) -> bool {
    let id = id.to_ascii_lowercase();
    !id.contains("orchestrator")
        && !["-low", "-medium", "-high", "-xhigh", "-max"]
            .iter()
            .any(|s| id.ends_with(s))
}

#[derive(Clone, Default, PartialEq)]
struct Choice {
    model: String,
    effort: String,
}

impl Choice {
    fn select(&mut self, model: &Model) {
        self.model.clone_from(&model.id);
        if let Some(e) = model
            .effort(&self.effort)
            .or_else(|| model.effort("high"))
            .or_else(|| model.efforts.last())
        {
            self.effort.clone_from(e);
        } else if self.effort.is_empty() {
            self.effort = "high".into();
        }
    }

    fn display<'a>(&'a self, models: &'a [Model]) -> &'a str {
        models
            .iter()
            .find(|m| m.command.is_none() && m.agent.id == "agy" && m.id == self.model)
            .map(|m| m.label.as_str())
            .unwrap_or(match self.model.as_str() {
                "gemini-4-neon" => "Gemini 4 Neon",
                "gemini-4-hydrogen" => "Gemini 4 Hydrogen",
                id => id,
            })
    }

    fn label(&self, models: &[Model]) -> String {
        format!("{} ({})", self.display(models), tag(&self.effort))
    }
}

#[derive(Clone, Default)]
pub(super) struct Roles {
    planner: Choice,
    executor: Choice,
}
impl Roles {
    pub(super) fn planner_hint(&self, models: &[Model]) -> String {
        format!("{} {}", self.planner.model, self.planner.display(models))
    }

    pub(super) fn trigger(&self, models: &[Model]) -> (String, Option<String>, String) {
        let label = self.planner.display(models);
        let short = ["Gemini 4 ", "Gemini 3.8 ", "Gemini 3.7 ", "Gemini 3.6 ", "Gemini 3.1 ", "Claude "]
            .iter()
            .find_map(|prefix| label.strip_prefix(prefix))
            .filter(|s| !s.is_empty())
            .unwrap_or(label);
        let effort = models.iter().any(|m| {
            m.command.is_none() && m.agent.id == "agy" && m.id == self.planner.model && !m.efforts.is_empty()
        }).then(|| self.planner.effort.clone()).filter(|e| !e.is_empty());
        let tip = format!("Orchestrator · Planner: {} · Executor: {} (Ctrl+Shift+M)",
            self.planner.label(models), self.executor.label(models));
        (format!("Orchestrator ({short})"), effort, tip)
    }

    pub(super) fn reconcile(&mut self, models: &[Model]) {
        for (role, choice) in [
            (Role::Planner, &mut self.planner),
            (Role::Executor, &mut self.executor),
        ] {
            let rows = role.candidates(models);
            if let Some(&m) = rows
                .iter()
                .find(|m| m.id.eq_ignore_ascii_case(&choice.model))
                .or_else(|| rows.first())
            {
                choice.select(m);
            } else if choice.model.is_empty() {
                choice.model = role.preferred()[0].into();
                choice.effort = "high".into();
            }
        }
    }

    fn backing<'a>(&self, requested: &'a str, models: &[Model]) -> &'a str {
        let planner = self.planner.model.to_ascii_lowercase();
        if planner.contains("argon") {
            return "gemini-pro-orchestrator-argon";
        }
        if planner.contains("carbon")
            || (requested == "gemini-pro-orchestrator"
                && !models.iter().any(|m| {
                    m.command.is_none() && m.agent.id == "agy" && m.id.eq_ignore_ascii_case("gemini-pro-orchestrator-neon")
                }))
        {
            return "gemini-pro-orchestrator";
        }
        if planner.contains("neon") {
            return "gemini-pro-orchestrator-neon";
        }
        requested
    }

    pub(super) fn apply(&self, requested: &str, models: &[Model], params: &mut Value) {
        params["agy_settings"] = Value::String(
            json!({"orchestrator":{
                "planner":self.planner.label(models), "executor": self.executor.label(models)
            }})
            .to_string(),
        );
        if self.planner == self.executor {
            params["model"] = json!(self.planner.model);
            if supports_effort(&self.planner.model) {
                params["effort"] = json!(self.planner.effort);
            }
        } else {
            params["model"] = json!(self.backing(requested, models));
        }
    }
}

impl Options {
    // Reject callbacks from a row replaced by a catalog refresh.
    fn edit_role(&mut self, role: Role, id: &str, effort: Option<&str>) {
        let Some(model) = role
            .candidates(&self.models)
            .into_iter()
            .find(|m| m.id == id)
        else {
            return;
        };
        let choice = match role {
            Role::Planner => &mut self.roles.planner,
            Role::Executor => &mut self.roles.executor,
        };
        if let Some(e) = effort {
            if let Some(e) = model.effort(e).filter(|_| choice.model == id) {
                choice.effort.clone_from(e);
            }
        } else {
            choice.select(model);
        }
    }
}

impl Agents {
    fn edit_role(
        &mut self,
        key: Key,
        role: Role,
        id: &str,
        effort: Option<&str>,
        cx: &mut Context<Self>,
    ) {
        if let Some(tab) = self.pending.model_mut(key).filter(|t| {
            t.options
                .selected(t.selected)
                .is_some_and(Model::orchestrator)
        }) {
            tab.options.edit_role(role, id, effort);
            self.sync(cx);
            cx.notify();
        }
    }

    pub(super) fn role_options(
        &self,
        t: &Tab,
        p: Palette,
        cx: &mut Context<Self>,
    ) -> impl IntoElement {
        let key = t.row.key;
        let zh = self.language.is_chinese();
        let roles = &t.options.roles;
        let mut body = div().flex().flex_col().gap(px(6.)).w_full();
        for role in [Role::Planner, Role::Executor] {
            let (choice, title, subtitle) = match role {
                Role::Planner => (
                    &roles.planner,
                    "Planner",
                    if zh {
                        "规划与审查"
                    } else {
                        "Planning and review"
                    },
                ),
                Role::Executor => (
                    &roles.executor,
                    "Executor",
                    if zh {
                        "搜索与执行"
                    } else {
                        "Search and execution"
                    },
                ),
            };
            if role == Role::Executor {
                body = body.child(div().my(px(2.)).h(px(1.)).bg(p.ink.opacity(0.08)));
            }
            let header = div()
                .flex()
                .items_center()
                .h(px(14.))
                .px(px(4.))
                .gap(px(5.))
                .child(
                    div()
                        .text_size(px(10.8))
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(p.muted)
                        .child(title),
                )
                .child(
                    div()
                        .text_size(px(10.))
                        .text_color(p.tertiary())
                        .child(subtitle),
                );
            let mut block = div()
                .flex()
                .flex_col()
                .gap(px(4.))
                .flex_shrink_0()
                .child(header);
            let models = role.candidates(&t.options.models);
            let mut list = div().flex().flex_col().gap(px(1.5));
            if models.is_empty() {
                list = list.child(
                    div()
                        .px(px(6.))
                        .py(px(3.))
                        .text_size(px(11.))
                        .text_color(p.tertiary())
                        .child(if zh {
                            "暂无可选模型"
                        } else {
                            "No available models"
                        }),
                );
            }
            for &model in &models {
                let id = model.id.clone();
                let on = id == choice.model;
                list = list.child(
                    div()
                        .id(gpui::SharedString::from(format!("role-{title}-{id}")))
                        .flex()
                        .items_center()
                        .h(px(21.))
                        .px(px(7.))
                        .gap(px(5.))
                        .rounded(px(5.5))
                        .text_size(px(11.4))
                        .when(on, |s| {
                            s.bg(p.selected)
                                .text_color(p.ink)
                                .font_weight(FontWeight::SEMIBOLD)
                        })
                        .when(!on, |s| s.text_color(p.muted).hover(move |s| s.bg(p.hover)))
                        .child(
                            div()
                                .flex_1()
                                .min_w_0()
                                .truncate()
                                .child(model.label.clone()),
                        )
                        .when(on, |s| {
                            s.child(sized_glyph("switcher-check", p.accent(), false, 9.5))
                        })
                        .on_click(
                            cx.listener(move |v, _, _, cx| v.edit_role(key, role, &id, None, cx)),
                        ),
                );
            }
            block = block.child(list);
            if let Some(m) = models
                .into_iter()
                .find(|m| m.id == choice.model && !m.efforts.is_empty())
            {
                let mut bar = div().flex().gap(px(3.));
                for effort in &m.efforts {
                    let id = m.id.clone();
                    let level = effort.clone();
                    let on = choice.effort == level;
                    let label = match tag(&level).as_str() {
                        "Medium" => "Med".into(),
                        other => other.to_owned(),
                    };
                    let help = format!("{title} · {}", tag(effort));
                    bar = bar.child(
                        div()
                            .id(gpui::SharedString::from(format!(
                                "role-effort-{title}-{level}"
                            )))
                            .flex()
                            .flex_1()
                            .min_w_0()
                            .h(px(20.))
                            .items_center()
                            .justify_center()
                            .text_size(px(10.2))
                            .deck_help(help.clone())
                            .rounded(px(5.))
                            .when(on, |s| {
                                s.font_weight(FontWeight::SEMIBOLD)
                                    .text_color(p.ink)
                                    .bg(p.selected)
                                    .border_1()
                                    .border_color(p.accent().opacity(0.65))
                            })
                            .when(!on, |s| {
                                s.font_weight(FontWeight::MEDIUM)
                                    .text_color(p.tertiary())
                                    .bg(p.pill().opacity(0.65))
                                    .hover(move |s| s.bg(p.hover))
                            })
                            .child(div().truncate().child(label))
                            .on_click(cx.listener(move |v, _, _, cx| {
                                v.edit_role(key, role, &id, Some(&level), cx)
                            })),
                    );
                }
                block = block.child(bar);
            }
            body = body.child(block);
        }
        if roles.planner == roles.executor {
            body = body.child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(5.))
                    .px(px(7.))
                    .py(px(4.))
                    .mt(px(2.))
                    .rounded(px(6.))
                    .bg(p.accent_soft().opacity(0.55))
                    .child(bolt(p.accent()))
                    .child(
                        div()
                            .flex_1()
                            .text_size(px(10.2))
                            .line_height(px(13.))
                            .text_color(p.muted)
                            .child(if zh {
                                "同模型同强度，将直接单模型运行"
                            } else {
                                "Runs as a single agent."
                            }),
                    ),
            );
        }
        body
    }
}

#[cfg(any(test, all(windows, debug_assertions, feature = "visual-tests")))]
fn sample_roles() -> Vec<Model> {
    catalog(&json!({"agents":[{"id":"agy","installed":true,"models":[
        {"id":"gemini-pro-orchestrator-neon","label":"Orchestrator (Neon)","is_default":true},
        {"id":"gemini-4-carbon","label":"Gemini 4 Carbon","efforts":["low","medium","high"]},
        {"id":"gemini-4-hydrogen","label":"Gemini 4 Hydrogen","efforts":["low","medium","high","xhigh"]},
        {"id":"gemini-4-neon","label":"Gemini 4 Neon","efforts":["low","medium","high","xhigh"]}
    ]}]}))
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl Agents {
    pub(in crate::workspace_view) fn sample_orchestrator(&mut self, cx: &mut Context<Self>) {
        let t = self.pending.tab_mut(self.selection.unwrap()).unwrap();
        assert!(t.client.upgrade().is_none());
        let models = sample_roles();
        t.selected = models[0].agent;
        t.row.icon = t.selected.icon();
        t.options.replace(models, t.selected);
        self.sync(cx);
        cx.notify();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn params(o: &Options) -> Value {
        let mut value = json!({});
        o.apply(o.models[0].agent, &mut value);
        value
    }
    fn settings(v: &Value) -> Value {
        let data: Value = serde_json::from_str(v["agy_settings"].as_str().unwrap()).unwrap();
        data["orchestrator"].clone()
    }
    fn options() -> Options {
        let mut o = Options::default();
        let models = sample_roles();
        let agent = models[0].agent;
        o.replace(models, agent);
        o
    }
    #[test]
    fn trigger_tracks_planner_and_describes_both_roles() {
        let mut o = options();
        assert_eq!(o.roles.trigger(&o.models).0, "Orchestrator (Neon)");
        // Effort clicks on an unselected model must not switch roles.
        o.edit_role(Role::Planner, "gemini-4-carbon", Some("low"));
        assert_eq!(o.roles.trigger(&o.models).0, "Orchestrator (Neon)");
        o.edit_role(Role::Planner, "gemini-4-carbon", None);
        o.edit_role(Role::Planner, "gemini-4-carbon", Some("low"));
        let (label, effort, tip) = o.roles.trigger(&o.models);
        assert_eq!(label, "Orchestrator (Carbon)");
        assert_eq!(effort.as_deref(), Some("low"));
        assert!(tip.contains("Gemini 4 Carbon (Low)"));
        assert!(tip.contains("Gemini 4 Hydrogen (High)"));
        assert_eq!(params(&o)["model"], "gemini-pro-orchestrator");
    }

    #[test]
    fn defaults_and_single_agent_launch_follow_role_choices() {
        let mut o = options();
        let v = params(&o);
        assert_eq!(v["model"], "gemini-pro-orchestrator-neon");
        assert!(v.get("effort").is_none());
        assert_eq!(
            settings(&v),
            json!({"planner":"Gemini 4 Neon (High)","executor":"Gemini 4 Hydrogen (High)"})
        );
        o.edit_role(Role::Executor, "gemini-4-neon", None);
        let v = params(&o);
        assert_eq!(v["model"], "gemini-4-neon");
        assert_eq!(v["effort"], "high");
        assert_eq!(settings(&v)["executor"], "Gemini 4 Neon (High)");
        o.edit_role(Role::Planner, "gemini-4-neon", Some("XHIGH"));
        let v = params(&o);
        assert!(v.get("effort").is_none());
        assert_eq!(settings(&v)["planner"], "Gemini 4 Neon (XHigh)");
        o.edit_role(Role::Planner, "gemini-4-carbon", None);
        assert_eq!(params(&o)["model"], "gemini-pro-orchestrator");
        assert_eq!(settings(&params(&o))["planner"], "Gemini 4 Carbon (High)");
        o.choose(1, true);
        assert!(params(&o).get("agy_settings").is_none());
    }

    #[test]
    fn fallback_refresh_rejects_stale_rows_and_foreign_providers() {
        let mut o = options();
        let agent = o.models[0].agent;
        o.edit_role(Role::Planner, "gemini-4-hydrogen", None);
        assert_eq!(o.roles.planner.model, "gemini-4-neon");
        let mut models = catalog(&json!({"agents":[{"id":"agy","installed":true,"models":[
            {"id":"gemini-pro-orchestrator","is_default":true},
            {"id":"gemini-4-argon","efforts":["low","medium"]},
            {"id":"custom-flash","efforts":["low","high"]}]},
            {"id":"codex","installed":true,"models":[{"id":"gemini-4-neon","efforts":["high"]}]}]}));
        o.replace(models.clone(), agent);
        o.edit_role(Role::Planner, "gemini-4-neon", Some("high"));
        assert_eq!(o.roles.planner.effort, "medium");
        assert_eq!(o.roles.executor.model, "custom-flash");
        let mut value = json!({});
        o.apply(agent, &mut value);
        assert_eq!(value["model"], "gemini-pro-orchestrator-argon");
        models.retain(|m| m.id != "custom-flash");
        o.replace(models, agent);
        assert_eq!(o.roles.executor.model, "gemini-4-argon");
        assert_eq!(o.roles.executor.effort, "medium");
    }

    #[test]
    fn enterprise_and_named_effort_variants() {
        let mut o = options();
        o.models[0].id = "gemini-pro-orchestrator".into();
        assert_eq!(params(&o)["model"], "gemini-pro-orchestrator");
        let models = catalog(&json!({"agents":[{"id":"agy","installed":true,"models":[
            {"id":"gemini-pro-orchestrator","is_default":true},{"id":"fixed-HIGH"}]}]}));
        let agent = models[0].agent;
        o.replace(models, agent);
        let v = params(&o);
        assert_eq!(v["model"], "fixed-HIGH");
        assert!(v.get("effort").is_none());
    }
}
