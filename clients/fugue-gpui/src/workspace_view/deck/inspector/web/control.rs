//! Match terminal requests to a local conversation. Browser commands
//! complete on the UI tick so neither pipe I/O nor navigation blocks GPUI.
mod domains;
use super::*;
use serde_json::json;
use tokio::sync::oneshot;

struct Pending {
    id: String,
    model: std::rc::Weak<Native>,
    deadline: Instant,
    reply: oneshot::Sender<Value>,
    private: bool,
    action: String,
    destination: String,
}

#[derive(Default)]
pub(in crate::workspace_view::deck::inspector) struct Control {
    listener: Option<pipe::Listener>,
    pending: Vec<Pending>,
    domains: domains::Domains,
    pub(super) stopped: bool,
}
fn error(message: &str) -> Value {
    json!({"ok":false,"error":message})
}
const STOPPED: &str = "the user stopped the agent's browser actions";
fn id(raw: &Value) -> Result<&str, &'static str> {
    let s = raw["id"].as_str().unwrap_or("").trim();
    if s.len() > 256 || s.chars().any(char::is_control) {
        return Err("invalid page id");
    }
    Ok(if s.is_empty() { "default" } else { s })
}

fn describe(action: &str, target: &str, zh: bool) -> String {
    match (action, zh) {
        ("navigate", true) => format!("打开 {target}"),
        ("navigate", false) => format!("Open {target}"),
        ("back", true) => "后退".into(),
        ("back", false) => "Go back".into(),
        ("forward", true) => "前进".into(),
        ("forward", false) => "Go forward".into(),
        ("reload", true) => "重新加载".into(),
        ("reload", false) => "Reload".into(),
        _ => action.into(),
    }
}
// An activity label is visible outside the address field. Do not repeat
// credentials, URL query parameters or fragments in the banner.
fn display_target(target: &str) -> Option<String> {
    let url = Url::parse(target).ok()?;
    Some(format!(
        "{}://{}",
        url.scheme(),
        &url[url::Position::BeforeHost..url::Position::AfterPath]
    ))
}
impl Control {
    pub(super) fn prompt(&self) -> Option<(Uuid, &str)> {
        self.domains.prompt()
    }
    pub(super) fn step(&self, zh: bool) -> Option<String> {
        if let Some((_, host)) = self.prompt() {
            return Some(describe("navigate", host, zh));
        }
        let pending = self.pending.last()?;
        Some(describe(&pending.action, &pending.destination, zh))
    }
    pub(super) fn toggle(&mut self) {
        self.stopped = !self.stopped;
        self.domains.stop();
        for pending in self.pending.drain(..) {
            if let Some(model) = pending.model.upgrade() {
                model.command(Action::Stop);
            }
            let _ = pending.reply.send(error(STOPPED));
        }
    }
    fn complete(&mut self) -> bool {
        let mut changed = self.domains.expire(Instant::now());
        let mut i = 0;
        while i < self.pending.len() {
            let p = &self.pending[i];
            let response = if let Some(model) = p.model.upgrade() {
                model.refresh();
                let s = model.status.borrow();
                if let Some(failure) = &s.failure {
                    error(&failure.describe(false))
                } else if s.load == Load::Idle {
                    let message = match p.action.as_str() {
                        "navigate" => format!("Navigated to {}", s.url),
                        "back" => "Went back".into(),
                        "forward" => "Went forward".into(),
                        _ => "Reloaded page".into(),
                    };
                    json!({"ok":true,"id":p.id,"url":s.url,"title":s.title,"ephemeral":p.private,"message":message})
                } else if Instant::now() >= p.deadline {
                    error("navigation timed out")
                } else {
                    i += 1;
                    continue;
                }
            } else {
                error("page was closed")
            };
            let _ = self.pending.remove(i).reply.send(response);
            changed = true;
        }
        changed
    }
}

impl Agents {
    pub(super) fn poll_commands(&mut self, w: &mut Window, cx: &mut Context<Self>) {
        let control = &mut self.inspector.control;
        if control.complete() {
            cx.notify();
        }
        if let Some((owner, request)) = control.domains.ready() {
            self.run_browser(request, Some(owner), w, cx);
            cx.notify();
            return;
        }
        let listener = control.listener.get_or_insert_with(pipe::Listener::start);
        let Ok(request) = listener.incoming.try_recv() else {
            return;
        };
        if request.reply.is_closed() {
            return;
        }
        self.run_browser(request, None, w, cx);
        cx.notify();
    }
    pub(super) fn decide_browser(
        &mut self,
        key: Uuid,
        allow: bool,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if let Some((owner, request)) = self.inspector.control.domains.decide(key, allow) {
            self.run_browser(request, Some(owner), w, cx);
        }
        cx.notify();
    }
    fn run_browser(
        &mut self,
        request: pipe::Request,
        pinned: Option<Owner>,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if request.reply.is_closed() {
            return;
        }
        let pipe::Request { data, reply } = request;
        macro_rules! finish {
            ($result:expr) => {{
                let _ = reply.send($result);
                return;
            }};
        }
        let op = data["op"].as_str().unwrap_or("");
        let action = match op {
            "open_url" => "open_url",
            "browser" => data["action"].as_str().unwrap_or(""),
            _ => finish!(error("unknown command")),
        };
        let Ok(id) = id(&data) else {
            finish!(error("invalid page id"))
        };
        let require_approval = action == "navigate"
            && self
                .owner
                .upgrade()
                .is_none_or(|workspace| workspace.read(cx).prefs.require_external_domain_approval);
        let i = &mut self.inspector;
        if action == "ls" {
            let mut pages = vec![];
            for (owner, preview) in i
                .previews
                .parked
                .iter()
                .chain(i.previews.owner.iter().map(|k| (k, &i.preview)))
            {
                for item in &preview.web.models {
                    item.native.refresh();
                    let s = item.native.status.borrow();
                    pages.push(json!({"thread":owner.0.pane,"id":item.id,"ephemeral":item.ephemeral,"title":s.title,"url":s.url,"loading":s.load!=Load::Idle}));
                }
            }
            pages.sort_by(|a, b| {
                (a["thread"].as_str(), a["id"].as_str())
                    .cmp(&(b["thread"].as_str(), b["id"].as_str()))
            });
            finish!(json!({"ok":true,"pages":pages}));
        }
        if i.control.stopped && op == "browser" {
            finish!(error(STOPPED))
        }
        let owner = if let Some(expected) = pinned {
            // A response may arrive after the user has switched threads or
            // replaced the terminal. Never redirect it to the new selection.
            self.rows
                .iter()
                .find(|r| r.key == expected.0)
                .and_then(|r| {
                    let pane = r.pane.upgrade();
                    if pane.as_ref().and_then(|p| p.agent()) != expected.1 {
                        return None;
                    }
                    if let Some(block) = data["block_id"].as_str() {
                        if pane.as_ref().and_then(|p| p.block_id.as_deref()) != Some(block) {
                            return None;
                        }
                    }
                    Some(expected)
                })
        } else if let Some(block) = data["block_id"].as_str() {
            self.rows
                .iter()
                .filter(|r| r.key.host.is_none())
                .find_map(|r| {
                    let pane = r.pane.upgrade()?;
                    (pane.block_id.as_deref() == Some(block)).then(|| (r.key, pane.agent()))
                })
        } else {
            i.previews.owner.clone()
        };
        let Some(owner) = owner else {
            finish!(error(
                "no conversation in Fugue Agents goes with this terminal"
            ))
        };
        let visible = Some(&owner) == i.previews.owner.as_ref();
        let url = if matches!(action, "open_url" | "navigate") {
            let Some(url) = data["url"].as_str().and_then(web_url) else {
                finish!(error("expected an HTTP or HTTPS URL"))
            };
            if require_approval {
                if let Some(host) = i.control.domains.check(&url) {
                    i.control
                        .domains
                        .ask(host, owner, pipe::Request { data, reply });
                    if !i.visible {
                        i.transition = Some((Instant::now(), i.progress(self.motion)));
                        i.visible = true;
                    }
                    return;
                }
            }
            Some(url)
        } else {
            None
        };
        let destination = url.as_deref().and_then(display_target).unwrap_or_default();
        if !matches!(
            action,
            "open_url" | "navigate" | "close" | "back" | "forward" | "reload"
        ) {
            finish!(error("unsupported Windows browser action"))
        }
        let Some(hwnd) = crate::app_icon::native::hwnd(w) else {
            finish!(error("Agents window unavailable"))
        };
        if !visible && url.is_none() && !i.previews.parked.contains_key(&owner) {
            if action == "close" {
                finish!(json!({"ok":true,"id":id,"closed":false}))
            }
            finish!(error("page not found"))
        }
        let target = if visible {
            &mut i.preview
        } else {
            i.previews.parked.entry(owner).or_default()
        };
        if action == "close" {
            let selected = target.web.active.as_deref() == Some(id);
            let closed = target.web.close(id);
            if selected {
                target.clear_item(cx);
                if visible {
                    i.tab = i.choice;
                    i.blur();
                    i.address = Draft::filter();
                }
            }
            finish!(json!({"ok":true,"closed":closed,"id":id}))
        }
        let model = if let Some(url) = url {
            let ephemeral = op == "browser" && data["ephemeral"] == "true";
            let reuse = op == "open_url"
                && data["id"].is_string()
                && target.web.active.as_deref() == Some(id);
            if !target.web.has_page() {
                target.clear_item(cx);
            }
            target.showing = true;
            target.unseen = !visible;
            let model = if reuse {
                target.web.page().unwrap().clone()
            } else {
                target.web.open(id, ephemeral, url, op == "browser")
            };
            model.start(hwnd);
            if visible {
                i.blur();
                i.tab = Tab::Preview;
                i.address = Draft::filter();
                if !i.visible {
                    i.transition = Some((Instant::now(), i.progress(self.motion)));
                    i.visible = true;
                }
            }
            if op == "open_url" {
                finish!(json!({"ok":true,"shown":visible}))
            }
            model
        } else {
            let Some(named) = target.web.find(id) else {
                finish!(error("page not found"))
            };
            let model = named.native.clone();
            model.refresh();
            let command = match action {
                "back" if model.status.borrow().back => Action::Back,
                "forward" if model.status.borrow().forward => Action::Next,
                "reload" => Action::Reload,
                _ => finish!(error("no history in that direction")),
            };
            model.command(command);
            model
        };
        let timeout = data["wait_ms"]
            .as_str()
            .and_then(|ms| ms.parse::<u64>().ok())
            .unwrap_or(10000)
            .clamp(500, 25000);
        let weak = Rc::downgrade(&model);
        if let Some(n) = i.control.pending.iter().position(|p| p.model.ptr_eq(&weak)) {
            let _ = i
                .control
                .pending
                .remove(n)
                .reply
                .send(error("navigation was superseded"));
        }
        i.control.pending.push(Pending {
            id: id.into(),
            private: model.private_profile.is_some(),
            model: weak,
            deadline: Instant::now() + Duration::from_millis(timeout),
            reply,
            action: action.to_owned(),
            destination,
        });
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn localized_activity_excludes_private_url_components() {
        let target = display_target("https://user@example.org:8080/path?q=abc#frag").unwrap();
        assert_eq!(
            describe("navigate", &target, true),
            "打开 https://example.org:8080/path"
        );
        assert_eq!(describe("reload", "", false), "Reload");
    }
    #[test]
    fn default_and_trimmed_page_ids() {
        assert_eq!(id(&json!({})), Ok("default"));
        assert_eq!(id(&json!({"id":"  中文  "})), Ok("中文"));
        assert!(id(&json!({"id":"a\nb"})).is_err());
        assert!(id(&json!({"id":"s".repeat(257)})).is_err());
    }
}
