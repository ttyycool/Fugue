//! Terminal-hosted Feishu settings. Route identities belong to the local
//! daemon, never to the displayed session name, tab position or GPUI entity.
use super::*;
use std::collections::HashSet;
mod view;

#[derive(Clone, Default, Debug, PartialEq, serde::Deserialize)]
#[serde(default)]
struct Chat {
    #[serde(alias = "chat_id")]
    id: String,
    #[serde(alias = "chat_name")]
    name: String,
    chat_mode: String,
    recent: bool,
}

impl Chat {
    fn label(&self) -> &str {
        if self.name.is_empty() {
            &self.id
        } else {
            &self.name
        }
    }
}

#[derive(Clone, Default, serde::Deserialize)]
#[serde(default)]
struct Entry {
    session_id: String,
    block_id: String,
    state: String,
    #[serde(flatten)]
    chat: Chat,
}

#[derive(Default, serde::Deserialize)]
struct Snapshot {
    configured: bool,
    editable: bool,
    routes: Vec<Entry>,
    session_defaults: Vec<Entry>,
    flat: Vec<Entry>,
    chats: Vec<Chat>,
}

fn key(id: &str) -> &str {
    id.strip_prefix("block:")
        .or_else(|| id.strip_prefix("session:"))
        .unwrap_or(id)
}

#[derive(Clone, Copy, PartialEq, Debug)]
enum Status {
    Direct,
    Flat,
    Bound,
    Pending,
}

#[derive(Clone)]
struct Row {
    id: String,
    title: String,
    status: Status,
    agent: Option<Agent>,
    chat: Option<Chat>,
}

#[derive(Clone)]
struct Group {
    id: String,
    title: String,
    default: Option<Chat>,
    tabs: Vec<Row>,
}

impl Snapshot {
    fn row(&self, id: &str, title: String) -> Row {
        let matches = |e: &&Entry| key(&e.block_id).eq_ignore_ascii_case(key(id));
        let (status, chat) = if let Some(row) = self.flat.iter().find(matches) {
            (Status::Flat, Some(row.chat.clone()))
        } else if let Some(row) = self.routes.iter().find(matches) {
            (
                if row.state == "bound" {
                    Status::Bound
                } else {
                    Status::Pending
                },
                Some(row.chat.clone()),
            )
        } else {
            (Status::Direct, None)
        };
        Row {
            id: id.into(),
            title,
            status,
            agent: None,
            chat,
        }
    }

    fn group(&self, id: &str, title: &str, tabs: Vec<Row>) -> Group {
        let default = self
            .session_defaults
            .iter()
            .find(|e| key(&e.session_id).eq_ignore_ascii_case(key(id)))
            .map(|e| e.chat.clone());
        Group {
            id: id.into(),
            title: title.into(),
            default,
            tabs,
        }
    }

    fn groups(&self, sessions: &[SessionModel]) -> Vec<Group> {
        sessions
            .iter()
            .filter(|s| s.remote_host_id.is_none())
            .filter_map(|s| {
                let id = s.server_session_id.as_deref()?;
                let tabs = s
                    .tabs
                    .iter()
                    .filter_map(|tab| {
                        let pane = s.panes.get(&tab.focused_pane)?;
                        if pane.exit.finished() {
                            return None;
                        }
                        let title = tab.display_title(&s.panes);
                        let mut row = self.row(
                            pane.block_id.as_ref()?,
                            if title.trim().is_empty() {
                                s.name.clone()
                            } else {
                                title
                            },
                        );
                        row.agent = relay_ui::detect(pane);
                        Some(row)
                    })
                    .collect();
                Some(self.group(id, &s.name, tabs))
            })
            .collect()
    }
}

#[derive(Default, PartialEq, Debug)]
struct Counts {
    defaults: usize,
    total: usize,
    routed: usize,
    flat: usize,
}

impl Counts {
    fn of(groups: &[Group]) -> Self {
        let mut n = Self::default();
        for g in groups {
            n.defaults += usize::from(g.default.is_some());
            for tab in &g.tabs {
                n.total += 1;
                match tab.status {
                    Status::Direct => (),
                    Status::Flat => n.flat += 1,
                    _ => n.routed += 1,
                }
            }
        }
        n
    }
}

impl Group {
    fn filtered(&self, query: &str, routed: bool) -> Vec<&Row> {
        let q = query.trim().to_lowercase();
        let hit = |s: &str| s.to_lowercase().contains(&q);
        let all = hit(&self.title) || self.default.as_ref().is_some_and(|c| hit(c.label()));
        self.tabs
            .iter()
            .filter(|row| {
                (!routed || row.status != Status::Direct)
                    && (all
                        || hit(&row.title)
                        || row
                            .chat
                            .as_ref()
                            .is_some_and(|c| hit(c.label()) || hit(&c.id)))
            })
            .collect()
    }

    // Applying a default is a session operation even with a filter active.
    fn different(&self) -> impl Iterator<Item = &Row> {
        self.tabs.iter().filter(|t| {
            t.status != Status::Flat
                && t.chat.as_ref().map(|c| &c.id) != self.default.as_ref().map(|c| &c.id)
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum Target {
    Session(String),
    Block(String),
}

impl Target {
    fn request(&self, chat: Option<&Chat>) -> (&'static str, Value) {
        match (self, chat) {
            (Self::Session(id), Some(chat)) => (
                "feishu.session_route.set",
                json!({
                    "session_id":id, "chat_id":chat.id, "chat_name":chat.label(), "chat_mode":chat.chat_mode
                }),
            ),
            (Self::Session(id), None) => ("feishu.session_route.clear", json!({"session_id":id})),
            (Self::Block(id), Some(chat)) => {
                ("feishu.route.set", json!({"block_id":id,"chat_id":chat.id}))
            }
            (Self::Block(id), None) => ("feishu.route.clear", json!({"block_id":id})),
        }
    }
}

#[derive(Clone)]
struct Picker {
    target: Target,
    position: gpui::Point<gpui::Pixels>,
    selected: Option<String>,
    index: usize,
    scroll: gpui::ScrollHandle,
}

#[derive(Default)]
pub(super) struct Routes {
    data: Option<Snapshot>,
    pending: Option<Instant>,
    loaded: Option<Instant>,
    notice: Option<(String, bool)>,
    copied: Option<(&'static str, Instant)>,
    open: bool,
    transition: Option<(Instant, f32)>,
    progress: f32,
    routed: bool,
    collapsed: HashSet<String>,
    pub(super) query: String,
    scroll: gpui::ScrollHandle,
    picker: Option<Picker>,
    #[cfg(any(test, all(windows, feature = "visual-tests")))]
    fixture: bool,
}

impl Routes {
    pub(super) fn disconnect(&mut self) {
        self.pending = None;
        self.loaded = None;
        self.notice = None;
        self.dismiss_menu();
        if let Some(data) = &mut self.data {
            data.editable = false;
        }
    }
    pub(super) fn invalidate(&mut self) {
        self.loaded = None;
    }
    pub(super) fn visible(&self) -> bool {
        self.open || self.progress > 0.
    }
    pub(super) fn blocks_input(&self) -> bool {
        self.picker.is_some() || (!self.open && self.visible())
    }
    pub(super) fn dismiss_menu(&mut self) {
        self.picker = None;
    }
    pub(super) fn reset_scroll(&mut self) {
        self.scroll = Default::default();
    }

    pub(super) fn animate(&mut self, w: &Window, now: Instant, animate: bool) {
        if integrations::disclosure(
            &mut self.transition,
            &mut self.progress,
            self.open,
            160,
            now,
            animate,
        ) {
            w.request_animation_frame();
        }
    }

    fn groups(&self, sessions: &[SessionModel]) -> Vec<Group> {
        let Some(data) = &self.data else {
            return Vec::new();
        };
        #[cfg(any(test, all(windows, feature = "visual-tests")))]
        if self.fixture {
            return preview_groups(data);
        }
        data.groups(sessions)
    }
}

#[derive(Clone)]
enum Request {
    Read,
    Refresh,
    Change(Target, Option<Chat>),
    Apply(String),
}

struct Operation {
    calls: Vec<((&'static str, Value), String)>,
    success: Option<String>,
}

fn substitute(template: &str, values: &[&str]) -> String {
    let mut s = String::new();
    let mut tail = template;
    for value in values {
        let Some(index) = tail.find("%d").into_iter().chain(tail.find("%@")).min() else {
            break;
        };
        s.push_str(&tail[..index]);
        s.push_str(value);
        tail = &tail[index + 2..];
    }
    s.push_str(tail);
    s
}

impl Routes {
    fn plan(
        &self,
        op: Request,
        sessions: &[SessionModel],
        language: Language,
    ) -> Option<Operation> {
        let mut calls = vec![];
        let mut success = None;
        if !matches!(op, Request::Read) {
            let data = self.data.as_ref()?;
            if !data.configured || !data.editable {
                return None;
            }
            let groups = self.groups(sessions);
            match op {
                Request::Read => unreachable!(),
                Request::Refresh => {
                    calls.push((("feishu.routes.refresh_chats", json!({})), String::new()))
                }
                Request::Change(target, chat) => {
                    let chat = match chat {
                        Some(choice) => Some(data.chats.iter().find(|c| c.id == choice.id)?),
                        None => None,
                    };
                    let name = match &target {
                        Target::Session(id) => &groups.iter().find(|g| &g.id == id)?.title,
                        Target::Block(id) => {
                            &groups
                                .iter()
                                .flat_map(|g| &g.tabs)
                                .find(|r| &r.id == id && r.status != Status::Flat)?
                                .title
                        }
                    };
                    success = Some(if matches!(target, Target::Session(_)) {
                        if let Some(c) = chat {
                            substitute(language.text("Set default group for \"%@\" to \"%@\". Future tabs inherit it; click \"Apply to Existing\" to update open tabs."), &[name, c.label()])
                        } else {
                            substitute(language.text("Cleared default group for \"%@\". Future tabs use Direct Message."), &[name])
                        }
                    } else if let Some(c) = chat {
                        substitute(
                            language.text("Routed \"%@\" to \"%@\"."),
                            &[name, c.label()],
                        )
                    } else {
                        substitute(language.text("Reset \"%@\" to Direct Message."), &[name])
                    });
                    calls.push((target.request(chat), name.clone()));
                }
                Request::Apply(id) => {
                    let group = groups.iter().find(|g| g.id == id)?;
                    for row in group.different() {
                        calls.push((
                            Target::Block(row.id.clone()).request(group.default.as_ref()),
                            row.title.clone(),
                        ));
                    }
                    if calls.is_empty() {
                        return None;
                    }
                    let flat = group
                        .tabs
                        .iter()
                        .filter(|r| r.status == Status::Flat)
                        .count();
                    let fmt = if flat == 0 {
                        "Applied \"%@\" default to %d existing tab(s)."
                    } else {
                        "Applied \"%@\" default to %d existing tab(s) (skipped %d flat-bound)."
                    };
                    success = Some(substitute(
                        language.text(fmt),
                        &[&group.title, &calls.len().to_string(), &flat.to_string()],
                    ));
                }
            }
        }
        Some(Operation { calls, success })
    }
}

impl FugueWorkspace {
    pub(super) fn load_routes(&mut self, cx: &mut Context<Self>) {
        if !self
            .local_server_info
            .as_ref()
            .is_some_and(|i| i.feishu_routes)
        {
            return;
        }
        let routes = &self.services.routes;
        if routes.pending.is_none()
            && routes
                .loaded
                .is_none_or(|last| last.elapsed() >= Duration::from_secs(60))
        {
            self.request_routes(Request::Read, cx);
        }
    }

    fn request_routes(&mut self, op: Request, cx: &mut Context<Self>) {
        if self.search.server_only || self.services.routes.pending.is_some() {
            return;
        }
        let Some(plan) = self
            .services
            .routes
            .plan(op, &self.sessions, self.prefs.language)
        else {
            return;
        };
        #[cfg(all(windows, feature = "visual-tests"))]
        if self.services.routes.fixture {
            self.services.routes.preview_apply(plan);
            cx.notify();
            return;
        }
        let Some(client) = self.local_server.clone().filter(|c| c.is_connected()) else {
            return;
        };
        // The bot editor has its own cancellation generation. Leaving this page
        // replaces Routes, so an old completion cannot update a later visit.
        let started = Instant::now();
        let origin = Arc::downgrade(&client);
        let language = self.prefs.language;
        let refresh = plan
            .calls
            .first()
            .is_some_and(|((method, _), _)| *method == "feishu.routes.refresh_chats");
        let routes = &mut self.services.routes;
        routes.pending = Some(started);
        routes.loaded = Some(started);
        cx.notify();
        cx.spawn(async move |view, cx| {
            let result = crate::remote::runtime()
                .spawn(async move {
                    let mut failures = Vec::new();
                    let total = plan.calls.len();
                    for ((method, params), title) in plan.calls {
                        match client.call_rpc_async(method, params).await {
                            Ok(reply) => {
                                if let Some(error) = reply["error"].as_str() {
                                    failures.push((title, error.to_owned()));
                                }
                            }
                            Err(e) => failures.push((title, e.to_string())),
                        }
                    }
                    // Read back even after partial failure. Never paint an optimistic route.
                    let value = client
                        .call_rpc_async("feishu.routes.get", json!({}))
                        .await?;
                    let snapshot = serde_json::from_value::<Snapshot>(value)?;
                    let banner = if let Some((title, first)) = failures.first() {
                        Some((
                            if total > failures.len() {
                                substitute(language.text("Updated %d tab(s), but \"%@\" failed: %@"), &[&(total - failures.len()).to_string(),title,first])
                            } else {
                                first.clone()
                            },
                            true,
                        ))
                    } else if refresh {
                        Some((substitute(language.text("Refreshed Feishu groups (%d available; DMs and scheduled-task groups excluded)."), &[&snapshot.chats.len().to_string()]),false))
                    } else {
                        plan.success.map(|s| (s, false))
                    };
                    Ok::<_, anyhow::Error>((snapshot, banner))
                })
                .await
                .map_err(anyhow::Error::from)
                .and_then(|r| r);
            let _ = view.update(cx, |v, cx| {
                let routes = &mut v.services.routes;
                if routes.pending != Some(started) {
                    return;
                }
                routes.pending = None;
                if !v.local_server.as_ref().is_some_and(|c| origin.ptr_eq(&Arc::downgrade(c))) {
                    *routes = Default::default();
                    cx.notify();
                    return;
                }
                match result {
                    Ok((data, banner)) => {
                        // Menu indices refer to the snapshot used when opened.
                        if routes.data.as_ref().is_some_and(|old| old.chats != data.chats || !data.editable) {
                            routes.dismiss_menu();
                        }
                        let data_editable = data.editable;
                        routes.data = Some(data);
                        if !routes.open || banner.is_some() || !data_editable {
                            routes.notice = banner;
                        }
                    }
                    Err(e) => routes.notice = Some((e.to_string(), true)),
                }
                cx.notify();
            });
        })
        .detach();
    }
}

#[cfg(any(test, all(windows, feature = "visual-tests")))]
fn preview_data() -> Snapshot {
    serde_json::from_value(json!({
        "configured":true, "editable":true,
        "session_defaults":[{"session_id":"session:test","chat_id":"oc_preview_dispatch","chat_name":"project 讨论","chat_mode":"topic"}],
        "routes":[{"block_id":"block:routed","session_id":"session:test","chat_id":"oc_preview_dispatch",
                    "chat_name":"project 讨论","state":"bound","chat_mode":"topic"}],
        "flat":[{"block_id":"flat","chat_id":"oc_preview_flat","chat_name":"Fugue 平铺测试群"}],
        "chats":[{"id":"oc_preview_dispatch","name":"project 讨论","chat_mode":"topic","recent":true},
                 {"id":"oc_preview_personal","name":"Copilot · Personal","chat_mode":"topic"},
                 {"id":"oc_preview_demo","name":"产品项目群","chat_mode":"group"},
                 {"id":"oc_preview_weekly","name":"团队周报同步","chat_mode":"group"}]
    })).unwrap()
}

#[cfg(any(test, all(windows, feature = "visual-tests")))]
fn preview_groups(data: &Snapshot) -> Vec<Group> {
    vec![data.group(
        "test",
        "Desktop",
        vec![
            data.row("direct", "Terminal".into()),
            Row {
                agent: Some(Agent::Codex),
                ..data.row("routed", "cp-fugue-route-ui".into())
            },
            data.row("flat", "cp-flat-bound".into()),
        ],
    )]
}

#[cfg(all(windows, feature = "visual-tests"))]
impl Routes {
    fn preview_apply(&mut self, plan: Operation) {
        let data = self.data.as_mut().unwrap();
        for ((op, args), _) in plan.calls {
            if op == "feishu.routes.refresh_chats" {
                data.chats = preview_data().chats;
                continue;
            }
            let chat = data.chats.iter().find(|c| c.id == args["chat_id"]).cloned();
            if let Some(id) = args["session_id"].as_str() {
                data.session_defaults
                    .retain(|e| key(&e.session_id) != key(id));
                if let Some(chat) = chat {
                    data.session_defaults.push(Entry {
                        chat,
                        session_id: id.into(),
                        ..Default::default()
                    });
                }
            } else {
                let id = args["block_id"].as_str().unwrap();
                data.routes.retain(|e| key(&e.block_id) != key(id));
                if let Some(chat) = chat {
                    data.routes.push(Entry {
                        chat,
                        block_id: id.into(),
                        state: "pending".into(),
                        ..Default::default()
                    });
                }
            }
        }
        self.notice = plan.success.map(|text| (text, false));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn counts_and_filter_distinguish_flat_bound_pending_and_direct() {
        let mut data = preview_data();
        data.routes.push(Entry {
            block_id: "flat".into(),
            state: "bound".into(),
            ..Default::default()
        });
        let groups = preview_groups(&data);
        let g = &groups[0];
        assert_eq!(
            Counts::of(&groups),
            Counts {
                defaults: 1,
                total: 3,
                routed: 1,
                flat: 1
            }
        );
        assert_eq!(g.filtered("", true).len(), 2);
        assert_eq!(g.filtered("  DESK ", false).len(), 3);
        assert_eq!(g.filtered("讨论", false).len(), 3);
        assert_eq!(g.filtered("OC_PREVIEW_DISPATCH", false).len(), 1);
        assert_eq!(g.filtered("平铺", true)[0].status, Status::Flat);
        assert_eq!(g.filtered("route-ui", true)[0].status, Status::Bound);
        assert!(g.filtered("Terminal", true).is_empty());
        assert_eq!(
            g.different().map(|r| r.id.as_str()).collect::<Vec<_>>(),
            ["direct"]
        );
        data.routes[0].state = "pending".into();
        data.session_defaults.clear();
        let g = preview_groups(&data).pop().unwrap();
        assert_eq!(g.different().next().unwrap().status, Status::Pending);
        assert_eq!(g.different().count(), 1);
    }

    #[test]
    fn rpc_targets_keep_session_defaults_and_open_blocks_separate() {
        let s = Target::Session("session:one".into());
        let b = Target::Block("block:two".into());
        let data = preview_data();
        let c = &data.chats[0];
        assert_eq!(
            s.request(Some(c)),
            (
                "feishu.session_route.set",
                json!({
                    "session_id":"session:one","chat_id":"oc_preview_dispatch","chat_name":"project 讨论","chat_mode":"topic"
                })
            )
        );
        assert_eq!(
            b.request(Some(c)),
            (
                "feishu.route.set",
                json!({"block_id":"block:two","chat_id":"oc_preview_dispatch"})
            )
        );
        assert_eq!(
            s.request(None),
            (
                "feishu.session_route.clear",
                json!({"session_id":"session:one"})
            )
        );
        assert_eq!(
            b.request(None),
            ("feishu.route.clear", json!({"block_id":"block:two"}))
        );
    }

    #[test]
    fn applying_defaults_ignores_filters_and_never_changes_flat_bindings() {
        let mut r = Routes {
            data: Some(preview_data()),
            fixture: true,
            query: "flat-bound".into(),
            routed: true,
            ..Default::default()
        };
        let plan = |r: &Routes| {
            r.plan(
                Request::Apply("test".into()),
                &[],
                Language::SimplifiedChinese,
            )
            .unwrap()
        };
        let add = plan(&r);
        assert_eq!(
            add.calls,
            vec![(
                (
                    "feishu.route.set",
                    json!({"block_id":"direct","chat_id":"oc_preview_dispatch"})
                ),
                "Terminal".into()
            )]
        );
        assert!(add.success.unwrap().contains("跳过 1 个"));
        r.data.as_mut().unwrap().session_defaults.clear();
        assert_eq!(
            plan(&r).calls[0].0,
            ("feishu.route.clear", json!({"block_id":"routed"}))
        );
        let d = r.data.as_mut().unwrap();
        let gone = d.chats.remove(0);
        assert!(r
            .plan(
                Request::Change(Target::Block("direct".into()), Some(gone)),
                &[],
                Language::English
            )
            .is_none());
        assert!(r
            .plan(
                Request::Change(Target::Block("flat".into()), None),
                &[],
                Language::English
            )
            .is_none());
    }

    #[test]
    fn paused_and_stale_destinations_cannot_issue_writes() {
        let mut r = Routes {
            data: Some(preview_data()),
            ..Default::default()
        };
        let lang = Language::English;
        let change = Request::Change(Target::Block("gone".into()), None);
        assert!(r.plan(change, &[], lang).is_none());
        assert!(r.plan(Request::Apply("gone".into()), &[], lang).is_none());
        r.data.as_mut().unwrap().editable = false;
        assert!(r.plan(Request::Refresh, &[], lang).is_none());
        assert!(r.plan(Request::Read, &[], lang).is_some());
        assert_eq!(substitute("%@ · %d", &["abc%@", "2"]), "abc%@ · 2");
    }
}
