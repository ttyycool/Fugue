//! Server settings, the permissions window and the welcome tab all follow
//! the local server. Selecting a remote terminal never changes their source.
use super::*;
use gpui::{Entity, WeakEntity, WindowHandle};
use serde_json::{json, Value};

const TITLE: &str = "Grant System Permissions";
const POLL: Duration = Duration::from_secs(3);
const KINDS:[(&str,&str,&str);4]=[
    ("accessibility","Accessibility","Lets programs in terminals control other apps, as desktop automation and computer-use agents do."),
    ("screen_recording","Screen & System Audio Recording","Lets programs in terminals capture the screen or the sound your Mac plays."),
    ("full_disk_access","Full Disk Access","Lets programs in terminals read protected folders such as Mail and Messages."),
    ("automation","Automation","Lets programs in terminals control other apps with AppleScript. macOS asks the first time a program tries."),
];

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Access {
    Granted,
    Denied,
    Unknown,
    NotApplicable,
}
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct Entry {
    access: Access,
    restart: bool,
    name: Option<String>,
}
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) enum Report {
    Loading,
    Offline,
    Unavailable,
    NotNeeded(&'static str),
    Supported {
        rows: [Entry; 4],
        bundle: Option<String>,
        borrowed: Option<String>,
    },
}

fn nonempty(value: &Value) -> Option<&str> {
    value.as_str().filter(|s| !s.is_empty())
}

fn app_name(component: &str) -> Option<&str> {
    component.strip_suffix(".app").filter(|name| !name.is_empty())
}

// These are paths reported by the server. Interpret their components as
// macOS paths even on Windows, without probing the client's filesystem.
fn borrowed_from(identity: &Value) -> Option<String> {
    if identity["responsible_is_self"].as_bool() != Some(false) {
        return None;
    }
    let path = nonempty(&identity["responsible_path"])?;
    let mut parts = path.rsplit('/').filter(|s| !s.is_empty());
    let executable = parts.next()?;
    Some(app_name(executable).or_else(|| parts.find_map(app_name))
        .unwrap_or(executable).to_owned())
}

fn entry_name(report: &Value, kind: &str) -> Option<String> {
    if !report["entries"].is_null() {
        return nonempty(&report["entries"][kind]["name"]).map(str::to_owned);
    }
    // Older servers only send the executable. Accessibility uses the
    // inner bundle, recording and disk access use the outermost app.
    if kind == "automation" {
        return None;
    }
    let identity = &report["identity"];
    let path = nonempty(&identity["executable"])?;
    let parts: Vec<_> = path.split('/').filter(|s| !s.is_empty()).collect();
    let [.., bundle, "Contents", "MacOS", _] = parts.as_slice() else { return None };
    let own = app_name(bundle)?;
    if kind != "accessibility" {
        if let Some(outer) = parts[..parts.len() - 4].iter().find_map(|s| app_name(s)) {
            return Some(outer.to_owned());
        }
    }
    Some(nonempty(&identity["bundle_name"]).unwrap_or(own).to_owned())
}

fn entries_hint(rows: &[Entry; 4], bundle: Option<&str>, language: Language) -> String {
    let mut groups: Vec<(&str, Vec<&str>)> = Vec::new();
    for (row, (_, title, _)) in rows.iter().zip(KINDS) {
        let Some(name) = row.name.as_deref() else { continue };
        if let Some((_, kinds)) = groups.iter_mut().find(|(n, _)| *n == name) {
            kinds.push(language.text(title));
        } else {
            groups.push((name, vec![language.text(title)]));
        }
    }
    if groups.len() < 2 {
        let name = groups.first().map(|g| g.0).or(bundle).unwrap_or("Fugue Server");
        return language.text("Programs in Fugue terminals get these permissions from Fugue Server, whichever app started it. Turn on “%@” in each list; macOS asks for it once.").replace("%@", name);
    }
    let zh = language.is_chinese();
    let apps = groups.into_iter().map(|(name, kinds)| {
        if zh {
            format!("{}里的“{name}”", kinds.join("、"))
        } else {
            format!("“{name}” under {}", kinds.join(", "))
        }
    }).collect::<Vec<_>>().join(if zh { "；" } else { "; " });
    language.text("Programs in Fugue terminals get these permissions from Fugue Server, whichever app started it. macOS lists them under different apps. Turn on %@.").replace("%@", &apps)
}

impl Report {
    fn parse(v: &Value) -> Self {
        match (v["platform"].as_str(), v["supported"].as_bool()) {
            (Some("windows"), Some(false)) => return Self::NotNeeded("Windows"),
            (Some("linux"), Some(false)) => return Self::NotNeeded("Linux"),
            (Some("macos"), Some(true)) if v["permissions"].is_object() => {}
            _ => return Self::Unavailable,
        }
        let entries = KINDS.map(|(id, _, _)| {
            let access = match v["permissions"][id].as_str() {
                Some("granted") => Access::Granted,
                Some("denied") => Access::Denied,
                Some("not_applicable") => Access::NotApplicable,
                _ => Access::Unknown,
            };
            let restart = access == Access::Granted
                && v["restart_required"]
                    .as_array()
                    .is_some_and(|a| a.iter().any(|k| k == id));
            let name = entry_name(v, id);
            Entry {
                access,
                restart,
                name,
            }
        });
        Self::Supported {
            rows: entries,
            bundle: nonempty(&v["identity"]["bundle_name"]).map(str::to_owned),
            borrowed: borrowed_from(&v["identity"]),
        }
    }
    fn accept_poll(&mut self, next: Report, same_pipe: bool) -> bool {
        // As in reloadPermissions, keep the last good reading on a
        // transient RPC error. A disconnect or new pipe invalidates it.
        if *self == next || (same_pipe && next == Self::Unavailable
            && matches!(self, Self::NotNeeded(_) | Self::Supported { .. }))
        {
            return false;
        }
        *self = next;
        true
    }

    pub(super) fn badge(&self) -> &'static str {
        match self {
            Self::Loading => "Checking…",
            Self::Offline => "Server offline",
            Self::Unavailable => "Status unavailable",
            Self::NotNeeded(_) => "Not needed",
            Self::Supported { rows: entries, .. } => {
                let granted = entries
                    .iter()
                    .filter(|e| e.access == Access::Granted)
                    .count();
                if granted == 0 {
                    "None granted yet"
                } else if entries.iter().any(|e| e.access == Access::Denied) {
                    "Some granted"
                } else {
                    "All granted"
                }
            }
        }
    }
    fn requestable(&self, index: usize) -> bool {
        matches!(self,Self::Supported { rows, .. } if rows.get(index).is_some_and(|r|matches!(r.access,Access::Denied|Access::Unknown)))
    }
}

// A valid response can have both flags false (already granted). An empty
// reply must not be presented as a successful permission request.
fn request_reply(value: &Value, kind: &str) -> bool {
    value["kind"].as_str() == Some(kind)
        && value["status"].is_string()
        && value["prompted"].is_boolean()
        && value["opened_settings"].is_boolean()
}

pub(super) struct Monitor {
    pub(super) report: Report,
    owner: WeakEntity<FugueWorkspace>,
    client: Option<Arc<FugueClient>>,
    endpoint: Option<String>,
    polling: Option<gpui::Task<()>>,
    request: Option<gpui::Task<()>>,
    failed: bool,
}
fn local(v: &FugueWorkspace) -> Option<Arc<FugueClient>> {
    v.local_server
        .as_ref()
        .filter(|c| c.host_id.is_none() && c.is_connected())
        .cloned()
}
impl Monitor {
    fn new(owner: WeakEntity<FugueWorkspace>, cx: &mut Context<Self>) -> Self {
        let mut m = Self {
            owner,
            report: Report::Loading,
            client: None,
            endpoint: (cfg!(windows)
                && !(cfg!(debug_assertions) && std::env::var_os("FUGUE_GPUI_DEV_DIR").is_some()))
            .then(crate::remote::local_endpoint),
            polling: None,
            request: None,
            failed: false,
        };
        m.poll(cx);
        m
    }
    fn poll(&mut self, cx: &mut Context<Self>) {
        let owner = self.owner.clone();
        let endpoint = self.endpoint.clone();
        let mut backup = self.client.clone();
        self.polling = Some(cx.spawn(async move |weak, cx| {
            loop {
                let Ok(client) = owner.update(cx, |v, _| local(v)) else {
                    let _ = weak.update(cx, |m, cx| {
                        m.client = None;
                        m.failed = false;
                        m.report = Report::Offline;
                        cx.notify()
                    });
                    break;
                };
                // Reconnect independently after a local service restart. The utility
                // must not reattach sessions or alter a workspace's PTY subscription.
                if client.is_none() && !backup.as_ref().is_some_and(|c| c.is_connected()) {
                    backup = None;
                    #[cfg(windows)]
                    if let Some(path) = endpoint.clone() {
                        backup = crate::remote::runtime()
                            .spawn(async move {
                                FugueClient::connect_windows_pipe(&path)
                                    .await
                                    .ok()
                                    .map(|(c, _)| c)
                            })
                            .await
                            .ok()
                            .flatten();
                    }
                }
                if client.is_some() {
                    backup = None;
                }
                let source = client.clone().or_else(|| backup.clone());
                let next = if let Some(c) = source.clone() {
                    crate::remote::runtime()
                        .spawn(async move {
                            match c.settings_features().await {
                                Ok(features) if features.iter().any(|f| f == "permissions.v1") => {}
                                _ if !c.is_connected() => return Report::Offline,
                                _ => return Report::Unavailable,
                            }
                            match c.call_rpc_async("server.permissions", json!({})).await {
                                Ok(v) => Report::parse(&v),
                                Err(_) if !c.is_connected() => Report::Offline,
                                Err(_) => Report::Unavailable,
                            }
                        })
                        .await
                        .unwrap_or(Report::Unavailable)
                } else {
                    Report::Offline
                };
                // Ignore a result from a pipe replaced during this round trip.
                let current = owner
                    .update(cx, |v, _| match (local(v), client.as_ref()) {
                        (Some(a), Some(b)) => Arc::ptr_eq(&a, b),
                        (None, None) => true,
                        _ => false,
                    })
                    .unwrap_or(false);
                if current
                    && weak
                        .update(cx, |m, cx| {
                            let same_pipe = m.client.as_ref().zip(source.as_ref())
                                .is_some_and(|(a, b)| Arc::ptr_eq(a, b));
                            let next = if source.as_ref().is_some_and(|c| c.is_connected()) {
                                next
                            } else {
                                Report::Offline
                            };
                            m.client = source;
                            let reset_error = !same_pipe || next == Report::Offline;
                            let cleared = reset_error && std::mem::take(&mut m.failed);
                            if m.report.accept_poll(next, same_pipe) || cleared {
                                cx.notify();
                            }
                        })
                        .is_err()
                {
                    break;
                }
                cx.background_executor().timer(POLL).await;
            }
        }));
    }
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(super) fn fixture_pipe(&mut self, path: String, cx: &mut Context<Self>) {
        assert!(self.endpoint.is_none());
        self.endpoint = Some(path);
        self.poll(cx);
    }
    fn request(&mut self, i: usize, cx: &mut Context<Self>) {
        if self.request.is_some() || !self.report.requestable(i) {
            return;
        }
        let Some(client) = self
            .client
            .clone()
            .filter(|c| c.host_id.is_none() && c.is_connected())
        else {
            self.report = Report::Offline;
            cx.notify();
            return;
        };
        // A newly installed workspace connection may already supersede
        // the utility's pipe before the next periodic read has run.
        let current = self.owner.upgrade().and_then(|v| local(v.read(cx)));
        if current.as_ref().is_some_and(|c| !Arc::ptr_eq(c, &client)) {
            self.report = Report::Loading;
            self.failed = false;
            self.poll(cx);
            cx.notify();
            return;
        }
        self.polling = None;
        self.failed = false;
        self.request = Some(cx.spawn(async move |weak, cx| {
            let result = crate::remote::runtime()
                .spawn(async move {
                    client
                        .call_rpc_async(
                            "server.permissions.request",
                            json!({"kind":KINDS[i].0,"open_settings":true}),
                        )
                        .await
                })
                .await;
            let _ = weak.update(cx, |m, cx| {
                m.request = None;
                m.failed = !matches!(result, Ok(Ok(ref v)) if request_reply(v, KINDS[i].0));
                m.poll(cx);
                cx.notify();
            });
        }));
        cx.notify();
    }
}
impl FugueWorkspace {
    pub(super) fn permission_monitor(&mut self, cx: &mut Context<Self>) -> Entity<Monitor> {
        if let Some(m) = self.permission_source.as_ref().and_then(|s| s.upgrade()) {
            return m;
        }
        let owner = cx.weak_entity();
        let m = cx.new(|cx| Monitor::new(owner, cx));
        self.permission_source = Some(m.downgrade());
        cx.observe(&m, |_, _, cx| cx.notify()).detach();
        m
    }
    pub(super) fn track_guide_permissions(&mut self, cx: &mut Context<Self>) {
        let visible = self
            .guide_tab()
            .is_some_and(|id| self.guides[&id].page == onboarding::Page::Integrations);
        if !visible {
            self.guide_permissions = None
        } else if self.guide_permissions.is_none() {
            self.guide_permissions = Some(self.permission_monitor(cx));
        }
    }
    pub(super) fn show_permissions(&mut self, w: &mut Window, cx: &mut Context<Self>) {
        self.overlay = ActiveOverlay::None;
        let report = self.permission_monitor(cx);
        let owner = cx.entity();
        w.defer(cx, move |_, cx| {
            if let Some(h) = handle(cx) {
                if h.update(cx, |panel, w, cx| {
                    panel.owner_watch = cx.observe(&owner, Panel::sync);
                    panel.report_watch = cx.observe(&report, |_, _, cx| cx.notify());
                    panel.buttons.cancel();
                    panel.source = report.clone();
                    panel.sync(owner.clone(), cx);
                    panel.focus.focus(w);
                    hotkey::show(w, cx);
                    cx.notify();
                })
                .is_ok()
                {
                    return;
                }
            }
            let bounds = gpui::Bounds::centered(None, gpui::size(px(560.), px(460.)), cx);
            let options = gpui::WindowOptions {
                window_bounds: Some(gpui::WindowBounds::Windowed(bounds)),
                titlebar: Some(gpui::TitlebarOptions {
                    title: Some(owner.read(cx).tr(TITLE).into()),
                    appears_transparent: true,
                    traffic_light_position: Some(gpui::point(px(13.), px(13.))),
                }),
                is_resizable: false,
                is_minimizable: false,
                window_min_size: Some(bounds.size),
                ..Default::default()
            };
            if let Err(err) = cx.open_window(options, |w, cx| {
                cx.new(|cx| Panel::new(&owner, report, w, cx))
            }) {
                tracing::error!("Opening system permissions: {err}")
            }
        });
    }
}

pub(super) struct Panel {
    focus: FocusHandle,
    lights: TrafficLights,
    icon: crate::app_icon::WindowIcon,
    app_icon: crate::app_icon::Choice,
    language: Language,
    native_title: String,
    theme: crate::theme::ThemeColors,
    owner_watch: gpui::Subscription,
    report_watch: gpui::Subscription,
    pub(super) source: Entity<Monitor>,
    buttons: settings_switch::Buttons,
}
pub(super) fn handle(cx: &gpui::App) -> Option<WindowHandle<Panel>> {
    cx.windows().into_iter().find_map(|h| h.downcast::<Panel>())
}
impl Panel {
    fn new(
        owner: &Entity<FugueWorkspace>,
        source: Entity<Monitor>,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self {
        install_close_handler(w, cx);
        let focus = cx.focus_handle();
        focus.focus(w);
        cx.observe_window_activation(w, |panel, w, cx| {
            if !w.is_window_active() {
                panel.buttons.cancel();
                panel.lights.reset()
            } else {
                panel.source.update(cx, |m, cx| {
                    if m.request.is_none() {
                        m.poll(cx)
                    }
                })
            }
            cx.notify();
        })
        .detach();
        let owner_watch = cx.observe(owner, Self::sync);
        let report_watch = cx.observe(&source, |_, _, cx| cx.notify());
        let ws = owner.read(cx);
        Self {
            focus,
            source,
            owner_watch,
            report_watch,
            buttons: Default::default(),
            lights: Default::default(),
            icon: Default::default(),
            native_title: String::new(),
            app_icon: ws.prefs.app_icon,
            language: ws.prefs.language,
            theme: ws.theme(),
        }
    }
    fn sync(&mut self, owner: Entity<FugueWorkspace>, cx: &mut Context<Self>) {
        let ws = owner.read(cx);
        let next = (ws.prefs.app_icon, ws.prefs.language, ws.theme());
        if (self.app_icon, self.language, self.theme) != next {
            (self.app_icon, self.language, self.theme) = next;
            cx.notify();
        }
    }
    fn key(&mut self, e: &KeyDownEvent, w: &mut Window, cx: &mut Context<Self>) {
        if self.lights.key(e, w, cx) {
            return;
        }
        match e.keystroke.key.as_str() {
            "escape" => close_native(w, cx),
            "w" if e.keystroke.modifiers.control => close_native(w, cx),
            _ => return,
        }
        cx.stop_propagation();
    }
}

// Reuse the same report, actions and pending state in both windows. The
// surrounding form supplies the group background and text colours.
pub(super) fn section(
    source: &Entity<Monitor>,
    language: Language,
    body: gpui::Div,
    buttons: &settings_switch::Buttons,
    ink: Hsla,
    muted: Hsla,
    cx: &gpui::App,
) -> gpui::Div {
    let state = source.read(cx);
    let pending = state.request.is_some();
    let tr = |s: &'static str| language.text(s);
    let zh = language.is_chinese();
    let hint = |text: String| {
        div()
            .text_size(px(11.))
            .line_height(px(15.))
            .text_color(muted)
            .child(text)
    };
    match &state.report {
        Report::Supported { rows: entries, bundle, borrowed } => {
            let mut rows = body;
            if let Some(app) = borrowed {
                let warning = tr("This server was started by an older version of %@, so its terminals still use %@'s permissions. Restart Fugue Server to give it its own.").replace("%@", app);
                rows = rows.child(hint(warning).py(px(8.)).text_color(rgb(0xff9500)));
            }
            for (i, entry) in entries.iter().enumerate() {
                let (id, name, detail) = KINDS[i];
                let mut description = tr(detail).to_string();
                if entry.access != Access::Granted {
                    if let Some(app) = &entry.name {
                        description.push_str(&if zh {
                            format!("在系统设置的列表中名为“{app}”。")
                        } else {
                            format!(" Listed as “{app}” in System Settings.")
                        });
                    }
                }
                let (label, color) = match entry.access {
                    Access::Granted if entry.restart => (
                        "Granted, takes effect after restarting Fugue Server",
                        rgb(0xff9500).into(),
                    ),
                    Access::Granted => ("Granted", rgb(0x34c759).into()),
                    Access::Denied => ("Not granted", rgb(0xff9500).into()),
                    Access::Unknown => ("Asked when needed", muted),
                    Access::NotApplicable => ("Not needed", muted),
                };
                let monitor = source.clone();
                rows = rows.child(
                    div()
                        .w_full()
                        .flex()
                        .items_center()
                        .gap(px(10.))
                        .py(px(10.))
                        .when(i != 0, |d| d.border_t_1().border_color(ink.opacity(0.11)))
                        .child(
                            div()
                                .flex_1()
                                .min_w_0()
                                .child(div().child(tr(name)))
                                .child(hint(description)),
                        )
                        .child(
                            div()
                                .flex()
                                .items_center()
                                .gap(px(5.))
                                .max_w(px(155.))
                                .text_size(px(11.))
                                .line_height(px(15.))
                                .child(
                                    div().flex_shrink_0().size(px(7.)).rounded_full().bg(color),
                                )
                                .child(tr(label)),
                        )
                        .when(state.report.requestable(i), |d| {
                            d.child(
                                buttons.form_button(id, !pending, ink, move |_, _, cx| {
                                    monitor.update(cx, |m, cx| m.request(i, cx))
                                })
                                .occlude()
                                .child(tr(if i < 2 { "Request…" } else { "Open System Settings" })),
                            )
                        }),
                );
            }
            let instructions = entries_hint(entries, bundle.as_deref(), language);
            div().child(rows).child(hint(instructions).pt(px(6.)))
                .when(entries.iter().any(|r| r.access == Access::Denied), |d| {
                    d.child(hint(tr("Switched on but still not granted? The entry is from an earlier build of the app: remove it with “−”, then add the app again.").to_owned()).pt(px(4.)))
                })
                .when(state.failed, |d| {
                    d.child(hint(tr("The permission request failed.").to_owned())
                        .pt(px(4.)).text_color(rgb(0xd04d48)))
                })
        }
        Report::Loading => body.py(px(12.)).child(hint(tr("Checking…").to_string())),
        Report::NotNeeded(platform) => {
            let text = tr("Not needed: a %@ server has no such permissions.").replace("%@", *platform);
            body.py(px(9.)).child(hint(text))
        }
        Report::Offline | Report::Unavailable => {
            let message = if state.report == Report::Offline {
                "The local Fugue Server is offline."
            } else {
                "This server does not report its permissions yet."
            };
            body.py(px(12.))
                .flex()
                .items_center()
                .gap(px(12.))
                .child(div().flex_1().child(hint(tr(message).to_string())))
                .child(
                    buttons.form_button("privacy", true, ink, |_, _, cx| {
                        cx.open_url("ms-settings:privacy")
                    }).occlude().child(tr("Open System Settings")),
                )
        }
    }
}

impl Render for Panel {
    fn render(&mut self, w: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        self.icon.sync(self.app_icon, w, cx);
        let t = self.theme;
        let tr = |s: &'static str| self.language.text(s);
        let ink: Hsla = rgb(if t.dark { 0xf2f2f2 } else { 0x1d1d1f }).into();
        let muted: Hsla = rgb(if t.dark { 0xa5a5aa } else { 0x68686c }).into();
        let surface = rgb(if t.dark { 0x343436 } else { 0xffffff });
        let title = tr(TITLE);
        if self.native_title != title {
            w.set_window_title(title);
            self.native_title = title.into();
        }
        let body = div()
            .w_full()
            .rounded(px(10.))
            .bg(surface)
            .border_1()
            .border_color(ink.opacity(0.09))
            .px(px(12.));
        let content = section(&self.source, self.language, body, &self.buttons, ink, muted, cx);
        div()
            .size_full()
            .relative()
            .flex()
            .flex_col()
            .track_focus(&self.focus)
            .bg(rgb(if t.dark { 0x28282a } else { 0xf6f6f6 }))
            .text_color(ink)
            .text_size(px(13.))
            .line_height(px(17.))
            .on_key_down(cx.listener(Self::key))
            .child(
                div()
                    .h(px(40.))
                    .w_full()
                    .flex_shrink_0()
                    .flex()
                    .items_center()
                    .justify_center()
                    .map(crate::chrome::draggable)
                    .font_weight(FontWeight::SEMIBOLD)
                    .child(title),
            )
            .child(
                div()
                    .id("permissions-content")
                    .flex_1()
                    .min_h_0()
                    .overflow_y_scroll()
                    .px(px(20.))
                    .pt(px(16.))
                    .pb(px(20.))
                    .child(
                        div()
                            .font_weight(FontWeight::SEMIBOLD)
                            .mb(px(7.))
                            .child(tr("System Permissions")),
                    )
                    .child(content),
            )
            .when(!cfg!(target_os = "macos"), |d| {
                d.child(
                    div()
                        .absolute()
                        .left(px(13.))
                        .top(px(13.))
                        .child(render_traffic_lights(
                            w,
                            &self.lights,
                            crate::chrome::WindowControls::CloseOnly,
                            &t,
                            |_, w, cx| close_native(w, cx),
                        )),
                )
            })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn non_applicable_is_distinct_from_unavailable() {
        for (platform, label) in [("windows", "Windows"), ("linux", "Linux")] {
            let r = Report::parse(&json!({"platform":platform,"supported":false}));
            assert_eq!(r, Report::NotNeeded(label));
            assert_eq!(r.badge(), "Not needed");
            assert!((0..4).all(|i| !r.requestable(i)));
        }
        for v in [
            Value::Null,
            json!({"platform":"windows"}),
            json!({"platform":"macos","supported":true}),
            json!({"supported":false}),
        ] {
            assert_eq!(Report::parse(&v), Report::Unavailable);
        }
        assert_ne!(Report::Offline.badge(), Report::Unavailable.badge());
    }
    #[test]
    fn polling_retains_success_only_on_the_same_live_pipe() {
        let mut report = Report::NotNeeded("Windows");
        assert!(!report.accept_poll(Report::Unavailable, true));
        assert_eq!(report, Report::NotNeeded("Windows"));
        assert!(report.accept_poll(Report::Offline, true));
        assert!(!report.accept_poll(Report::Offline, false));
        assert!(report.accept_poll(Report::NotNeeded("Linux"), false));
        assert!(report.accept_poll(Report::Unavailable, false));
        assert_eq!(report, Report::Unavailable);
    }

    #[test]
    fn nested_legacy_bundle_matches_the_permission_lists_in_both_languages() {
        let mut value = json!({
            "platform":"macos", "supported":true, "permissions":{},
            "identity":{
                "executable":"/Applications/Fugue.app/Contents/Helpers/Fugue Server.app/Contents/MacOS/fugue-server",
                "bundle_name":"Fugue Server Dev",
                "responsible_is_self":false,
                "responsible_path":"/Applications/Old Fugue.app/Contents/MacOS/Fugue"
            }
        });
        let Report::Supported { rows, bundle, borrowed } = Report::parse(&value) else { panic!() };
        assert_eq!(borrowed.as_deref(), Some("Old Fugue"));
        assert_eq!(rows[0].name.as_deref(), Some("Fugue Server Dev"));
        assert_eq!(rows[1].name.as_deref(), Some("Fugue"));
        assert_eq!(rows[2].name, rows[1].name);
        assert_eq!(rows[3].name, None);
        let en = entries_hint(&rows, bundle.as_deref(), Language::English);
        assert!(en.contains("“Fugue Server Dev” under Accessibility"));
        assert!(en.contains("“Fugue” under Screen & System Audio Recording, Full Disk Access"));
        let zh = entries_hint(&rows, bundle.as_deref(), Language::SimplifiedChinese);
        assert!(zh.contains("辅助功能里的“Fugue Server Dev”"));
        assert!(zh.contains("屏幕与系统音频录制、完全磁盘访问权限里的“Fugue”"));

        // A newer server can explicitly report that a list has no entry.
        value["entries"] = json!({"screen_recording":{"name":"Recorder"}});
        value["identity"]["responsible_is_self"] = json!(true);
        let Report::Supported { rows, bundle, borrowed } = Report::parse(&value) else { panic!() };
        assert_eq!(borrowed, None);
        assert_eq!(rows[0].name, None);
        assert_eq!(rows[1].name.as_deref(), Some("Recorder"));
        assert_eq!(rows[2].name, None);
        assert!(entries_hint(&rows, bundle.as_deref(), Language::English)
            .contains("“Recorder” in each list"));
    }

    #[test]
    fn permission_replies_require_a_matching_kind_and_both_result_flags() {
        let mut answer = json!({
            "kind":"accessibility", "status":"granted", "prompted":false, "opened_settings":false
        });
        assert!(request_reply(&answer, "accessibility"));
        assert!(!request_reply(&answer, "automation"));
        answer["prompted"] = Value::Null;
        assert!(!request_reply(&answer, "accessibility"));
        assert!(!request_reply(&Value::Null, "accessibility"));
    }

    #[test]
    fn badge_ignores_uncheckable_and_restart_preserves_grant() {
        let mut report = json!({"platform":"macos","supported":true,
            "permissions":{"accessibility":"denied","screen_recording":"denied","full_disk_access":"not_applicable","automation":"unknown"},
            "restart_required":["accessibility","screen_recording"],
            "entries":{"accessibility":{"name":"Fugue Server"}}});
        assert_eq!(Report::parse(&report).badge(), "None granted yet");
        report["permissions"]["accessibility"] = json!("granted");
        let r = Report::parse(&report);
        assert_eq!(r.badge(), "Some granted");
        assert_eq!(
            (0..5).map(|i| r.requestable(i)).collect::<Vec<_>>(),
            vec![false, true, false, true, false]
        );
        let Report::Supported { rows, .. } = r else { panic!() };
        assert!(rows[0].restart && !rows[1].restart);
        assert_eq!(rows[0].name.as_deref(), Some("Fugue Server"));
        report["permissions"]["screen_recording"] = json!("granted");
        assert_eq!(Report::parse(&report).badge(), "All granted");
    }
}
