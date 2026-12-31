//! Relay directory and disclosure controls shared by the Remote Hosts sections.
use super::*;
use crate::host_settings::Machine;

pub(in crate::workspace_view::server_ui) fn symbol(
    path: &str,
    ink: Hsla,
    size: f32,
) -> impl IntoElement + use<> {
    let c = gpui::Rgba::from(ink);
    let byte = |n: f32| (n * 255.).round() as u8;
    let image = format!(
        r##"<svg xmlns="http://www.w3.org/2000/svg" width="40" height="40" viewBox="0 0 20 20"><path d="{path}" stroke="#{:02x}{:02x}{:02x}" stroke-width="1.65" fill="none" stroke-linecap="round" stroke-linejoin="round"/></svg>"##,
        byte(c.r),
        byte(c.g),
        byte(c.b)
    );
    super::svg(image.into_bytes(), size)
}

fn machine_icon(os: &str) -> (&'static str, String) {
    match os.to_ascii_lowercase().as_str() {
        "windows" => (
            "M1 4H12V13H1Z M6.5 13V16M4 16H9 M15 3H19V16H15Z M17 6V7",
            "Windows".into(),
        ),
        "darwin" | "macos" => ("M3 14V4H17V14 M1 15H19L18 16H2Z", "macOS".into()),
        "linux" => (
            "M2 3H18V9H2Z M2 12H18V18H2Z M5 6H6 M5 15H6 M13 6H15 M13 15H15",
            "Linux".into(),
        ),
        _ => (
            "M2 3H18V14H2Z M10 14V17M7 17H13",
            os.chars()
                .take(1)
                .flat_map(char::to_uppercase)
                .chain(os.chars().skip(1))
                .collect(),
        ),
    }
}

fn relative(seconds: i64, chinese: bool) -> String {
    let seconds = seconds.max(0);
    let (n, en, zh) = match seconds {
        0 => return if chinese { "刚刚" } else { "now" }.into(),
        1..=59 => (seconds, "second", "秒"),
        60..=3599 => (seconds / 60, "minute", "分钟"),
        3600..=86399 => (seconds / 3600, "hour", "小时"),
        86400..=604799 => (seconds / 86400, "day", "天"),
        604800..=2591999 => (seconds / 604800, "week", "周"),
        2592000..=31535999 => (seconds / 2592000, "month", "个月"),
        _ => (seconds / 31536000, "year", "年"),
    };
    if chinese {
        format!("{n} {zh}前")
    } else {
        format!("{n} {en}{} ago", if n == 1 { "" } else { "s" })
    }
}

// A refresh can replace a machine between mouse-down and mouse-up.
// Bind the command to the advertised route and the host it matched,
// without holding credentials, the row index or the elapsed time.
#[derive(Clone, PartialEq, Eq, Hash)]
pub(in crate::workspace_view::server_ui) struct RelayTarget {
    pub(super) name: String,
    pub(super) address: String,
    pub(super) saved: Option<HostTarget>,
}

impl RelayTarget {
    pub(super) fn new(machine: &Machine, hosts: &[RemoteHostRuntime]) -> Self {
        Self {
            name: machine.name.clone(),
            address: machine.address.clone(),
            saved: hosts.iter().find(|host| machine.known(&host.record.address))
                .map(|host| HostTarget::new(&host.record)),
        }
    }

    pub(super) fn key(&self) -> SharedString {
        use std::hash::{DefaultHasher, Hash, Hasher};
        let mut revision = DefaultHasher::new();
        self.hash(&mut revision);
        format!("relay-machine-{}", revision.finish()).into()
    }

    pub(super) fn current(&self, page: &HostPage, hosts: &[RemoteHostRuntime]) -> bool {
        page.report.as_ref().is_some_and(|report| report.machines.iter().any(|machine| {
            machine.address == self.address && Self::new(machine, hosts) == *self
        }))
    }
}

// The standalone service can save a host but has no terminal window
// in which to create a session on an already registered machine.
#[derive(Debug, PartialEq, Eq)]
enum Accessory {
    Connect,
    NewSession(Uuid),
    None,
}

fn accessory(saved: Option<Uuid>, server_only: bool) -> Accessory {
    match saved {
        None => Accessory::Connect,
        Some(_) if server_only => Accessory::None,
        Some(id) => Accessory::NewSession(id),
    }
}

impl FugueWorkspace {
    fn machine_subtitle(&self, m: &Machine) -> String {
        let mut parts = Vec::new();
        if let Some(at) = m.connected_at.filter(|v| *v > 0) {
            let since = time::OffsetDateTime::now_utc().unix_timestamp() - at;
            parts.push(
                self.tr("Connected %@")
                    .replace("%@", &relative(since, self.prefs.language.is_chinese())),
            );
        }
        if !m.direct_urls.is_empty() {
            parts.push(self.tr("direct address available").to_string());
        }
        parts.push(m.address.clone());
        parts.join(" · ")
    }

    fn machine(&self, i: usize, m: &Machine, cx: &mut Context<Self>) -> gpui::Div {
        let t = self.theme();
        let (icon, os) = machine_icon(&m.os);
        let target = RelayTarget::new(m, &self.remote_hosts);
        let saved = target.saved.as_ref().map(|host| host.id);
        let badge = |label: String, color: Hsla| {
            div()
                .flex_shrink_0()
                .max_w(px(78.))
                .truncate()
                .text_size(px(10.))
                .line_height(px(15.))
                .px(px(6.))
                .rounded_full()
                .text_color(color)
                .bg(color.opacity(0.14))
                .font_weight(FontWeight::SEMIBOLD)
                .child(label)
        };
        let action = accessory(saved, self.search.server_only);
        let subtitle = self.machine_subtitle(m);
        let tip = subtitle.clone();
        let name = m.name.clone();
        let version = m.server_version.as_deref().filter(|v| !v.is_empty());
        self.host_rule()
            .gap(px(10.))
            .min_h(px(56.))
            .py(px(10.))
            .child(
                div()
                    .size(px(28.))
                    .flex_shrink_0()
                    .rounded(px(7.))
                    .bg(t.accent_solid.opacity(0.12))
                    .flex()
                    .items_center()
                    .justify_center()
                    .child(symbol(icon, t.accent_solid, 16.)),
            )
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .flex()
                    .flex_col()
                    .gap(px(2.))
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .gap(px(6.))
                            .line_height(px(17.))
                            .child(
                                div()
                                    .id(("machine-name", i))
                                    .min_w_0()
                                    .truncate()
                                    .font_weight(FontWeight::MEDIUM)
                                    .child(name.clone())
                                    .tooltip(move |_, cx| {
                                        update_notice::detail(name.clone(), t, cx)
                                    }),
                            )
                            .child(badge(os, t.secondary))
                            .when_some(version, |d, v| {
                                d.child(
                                    self.detail(format!("v{v}"))
                                        .max_w(px(64.))
                                        .truncate()
                                        .text_size(px(10.5)),
                                )
                            })
                            .when(saved.is_some(), |v| {
                                v.child(badge(self.tr("Added").into(), rgb(0x2ba64d).into()))
                            }),
                    )
                    .child(
                        div()
                            .id(("machine-info", i))
                            .w_full()
                            .h(px(14.))
                            .overflow_hidden()
                            .child(
                                gpui::canvas(
                                    |_, _, _| (),
                                    move |bounds, _, w, cx| {
                                        let label = caption::middle_label(
                                            w,
                                            &subtitle,
                                            11.,
                                            bounds.size.width.into(),
                                        );
                                        let run = gpui::TextRun {
                                            len: label.len(),
                                            font: w.text_style().font(),
                                            color: t.secondary,
                                            background_color: None,
                                            underline: None,
                                            strikethrough: None,
                                        };
                                        let line = w.text_system().shape_line(
                                            label.into(),
                                            px(11.),
                                            &[run],
                                            None,
                                        );
                                        let _ =
                                            line.paint(bounds.origin, bounds.size.height, w, cx);
                                    },
                                )
                                .size_full(),
                            )
                            .tooltip(move |_, cx| update_notice::detail(tip.clone(), t, cx)),
                    ),
            )
            .map(|v| match action {
                Accessory::NewSession(_) => v.child(self.host_button(
                    target.key(),
                    "New Session",
                    HostAction::RelaySession(target),
                    false,
                    cx,
                )),
                Accessory::Connect => v.child(self.host_add_button(Some(target), cx)),
                Accessory::None => v,
            })
    }

    pub(super) fn machines(&self, cx: &mut Context<Self>) -> gpui::Div {
        let report = self.services.hosts.report.as_ref();
        let Some((c, base)) = report.and_then(|c| c.base().map(|base| (c, base))) else {
            return self.panel().py(px(11.)).child(
                self.detail(self.tr("Connect to a relay above to see the other machines on it.")),
            );
        };
        let heading = if let Some(err) = c.discovery_error {
            self.tr(err).into()
        } else {
            self.tr("Other Fugue Servers on %@ (%d)")
                .replace("%d", &c.machines.len().to_string())
                .replace("%@", &base)
        };
        let error = c.discovery_error.is_some();
        let pending = self.services.hosts.discovery.as_ref().map(|p| p.since);
        let empty = c.machines.is_empty() && !error && pending.is_none();
        self.panel()
            .child(div().min_h(px(41.)).flex().items_center().gap(px(8.)).py(px(7.))
                .when(error,|d|d.child(symbol("M10 2L19 17H1Z M10 8V11M10 14V14.5",rgb(0xff9500).into(),14.)))
                .child(self.detail(heading).flex_1().min_w_0()
                    .when(error,|v|v.text_color(rgb(0xde443e)).line_clamp(2))
                    .when(!error,|v|v.text_size(px(12.)).line_height(px(16.)).truncate()))
                .when_some(pending, |d, at| d.child(applying_indicator(at, self.theme().secondary,
                    self.prefs.motion != Motion::Off && !crate::config::reduce_motion())))
                .child(self.relay_icon_button("refresh-machines","Refresh online machines on relay",
                    "M17 9A7 7 0 1 1 10 3L14 4 M11 1L14 4L10 7",HostAction::Refresh,false,cx)))
            .when(empty,|d|d.child(self.host_rule().py(px(10.))
                .child(self.detail(self.tr("No other Fugue Server is on this relay yet. Connect another machine to the same relay (its Remote Hosts page, or fugue-server --relay on a server) and it appears here.")).min_w_0().flex_1())))
            .children(c.machines.iter().enumerate().map(|(i,m)|self.machine(i,m,cx)))
            .when(!empty,|d|d.child(self.host_rule().py(px(10.)).child(
                self.detail(self.tr("Connecting asks for the machine's token: type it, or import the QR code its Remote Hosts page shows. It is never filled in from this list.")).min_w_0().flex_1())))
    }

    fn relay_icon_button(
        &self,
        id: impl Into<gpui::ElementId>,
        label: &'static str,
        path: &str,
        action: HostAction,
        done: bool,
        cx: &Context<Self>,
    ) -> gpui::Stateful<gpui::Div> {
        let t = self.theme();
        let help = self.tr(label);
        let disabled = !self.services.allows_action(&Action::Host(action.clone()))
            || (matches!(action, HostAction::Refresh) && self.services.hosts.discovery.is_some());
        let ink = if done {
            rgb(0x34b759).into()
        } else {
            t.secondary
        };
        div()
            .id(id)
            .size(px(20.))
            .rounded(px(5.))
            .flex_shrink_0()
            .flex()
            .items_center()
            .justify_center()
            .child(symbol(
                if done { "M3 10L8 15L17 4" } else { path },
                ink,
                15.,
            ))
            .tooltip(move |_, cx| update_notice::detail(help, t, cx))
            .when(disabled, |d| d.opacity(0.4))
            .when(!disabled, |d| {
                d.cursor_pointer()
                    .hover(move |s| s.bg(t.hover_fill()))
                    .active(|s| s.opacity(0.6))
                    .on_click(cx.listener(move |this, _, _, cx| {
                        this.service_action(Action::Host(action.clone()), cx)
                    }))
            })
    }

    pub(super) fn deploy_help(&self, cx: &Context<Self>) -> gpui::Div {
        let h = &self.services.hosts;
        let progress = h.progress;
        let ink = self.theme().fg_alpha(0.38);
        let arrow = gpui::canvas(
            |_, _, _| (),
            move |b, _, w, _| {
                let (sin, cos) = (progress * std::f32::consts::FRAC_PI_2).sin_cos();
                let pt = |x: f32, y: f32| {
                    b.origin + gpui::point(px(5. + x * cos - y * sin), px(5. + x * sin + y * cos))
                };
                let mut path = gpui::PathBuilder::stroke(px(1.5));
                path.move_to(pt(-1.7, -3.4));
                path.line_to(pt(1.7, 0.));
                path.line_to(pt(-1.7, 3.4));
                if let Ok(p) = path.build() {
                    w.paint_path(p, ink);
                }
            },
        )
        .size(px(10.));
        let row = self
            .host_rule()
            .id("deploy-relay")
            .cursor_pointer()
            .pt(px(2.))
            .gap(px(1.5))
            .text_size(px(12.5))
            .child(arrow)
            .child(self.tr("Deploy a relay server"))
            .on_click(cx.listener(|this, _, _, cx| {
                this.service_action(Action::Host(HostAction::Deploy), cx)
            }));
        let height = h.deploy_height.clone();
        // Measure the uncollapsed text at the current width. Only the outer
        // clip changes height, so long commands and translated text reflow.
        div().child(row).when(progress>0.,|d|d.child(
            div().overflow_hidden().opacity(progress).when(progress<1.,|d|d.h(px(height.get().unwrap_or(112.)*progress)))
                .child(div().relative().w_full().flex_shrink_0().pl(px(13.)).pb(px(10.)).pt(px(4.))
                    .child(gpui::canvas(move|b,_,_|height.set(Some(f32::from(b.size.height))), |_,_,_,_|{}).absolute().inset_0())
                    .child(self.detail(self.tr("On a server both machines can reach (Python 3.7+, port open):")))
                    .child(div().flex().gap(px(6.)).items_center().py(px(6.))
                        .child(self.host_label(HostLabel::Deploy,h.command(),self.theme().secondary,cx))
                        .child(self.relay_icon_button(("copy-deploy", usize::from(h.deploy_port())),"Copy deploy command","M7 7H17V18H7Z M4 13H2V2H12V4",
                           HostAction::Copy(CopyKind::Deploy, usize::from(h.deploy_port())),h.copied(CopyKind::Deploy),cx)))
                    .child(self.detail(self.tr("The script prints the relay's access token: paste it into Relay access token above. Every machine that uses this relay needs the same relay token, and its own server token to be connected to."))))))
    }
}

#[test]
fn only_a_terminal_workspace_can_open_an_added_relay_machine() {
    let id = Uuid::new_v4();
    assert_eq!(accessory(Some(id), true), Accessory::None);
    assert_eq!(accessory(Some(id), false), Accessory::NewSession(id));
    for standalone in [true, false] {
        assert_eq!(accessory(None, standalone), Accessory::Connect);
    }
}

#[test]
fn relay_click_tracks_the_advertised_route_and_current_saved_match() {
    let mut report: HostSettings = serde_json::from_value(json!({
        "config": {}, "effective": {"auth_token":"fixture"},
        "mobile_pairing":{"reason":"loopback_only","via":"none"}
    })).unwrap();
    report.set_nodes("https://relay.example", serde_json::from_value(json!([{
        "tunnelId":"studio_12", "relayPath":"/t/studio_12", "name":"Studio",
        "os":"windows", "directUrls":["https://studio.example/"]
    }])).unwrap());
    let mut page = HostPage { report: Some(report), ..Default::default() };
    let target = |page: &HostPage, hosts: &[RemoteHostRuntime]| {
        RelayTarget::new(&page.report.as_ref().unwrap().machines[0], hosts)
    };
    let connect = target(&page, &[]);
    assert!(connect.current(&page, &[]));
    let mut hosts = [RemoteHostRuntime {
        record: RemoteHostRecord {
            id: Uuid::new_v4(), label: "Studio".into(), token: None,
            address: "https://studio.example".into(), kind: RemoteHostKind::Https,
        },
        status: RemoteHostStatus::Reconnecting(1),
        client: None,
    }];
    let open = target(&page, &hosts);
    assert_ne!(connect.key(), open.key());
    assert!(!connect.current(&page, &hosts));
    assert_eq!(open.saved.as_ref().unwrap().id, hosts[0].record.id);
    hosts[0].status = RemoteHostStatus::Connected(Default::default());
    page.report.as_mut().unwrap().machines[0].connected_at = Some(100);
    assert!(open.current(&page, &hosts));
    hosts[0].record.address = connect.address.clone();
    assert!(!open.current(&page, &hosts));
    let relayed = target(&page, &hosts);
    page.report.as_mut().unwrap().machines[0].address =
        "https://another.example/t/studio_12".into();
    assert_ne!(relayed.key(), target(&page, &hosts).key());
    assert!(!relayed.current(&page, &hosts));
    assert!(!connect.current(&page, &[]));
    page.report = None;
    assert!(!connect.current(&page, &[]));
}

#[test]
fn localized_machine_details() {
    assert_eq!(machine_icon("Darwin").1, "macOS");
    assert_eq!(machine_icon("LINUX").1, "Linux");
    assert_eq!(relative(-1, false), "now");
    assert_eq!(relative(60, false), "1 minute ago");
    assert_eq!(relative(7260, true), "2 小时前");
}

pub(in crate::workspace_view::server_ui) fn lock(ink: Hsla) -> impl IntoElement {
    div().flex_shrink_0().child(symbol(
        "M4 8H16V18H4Z M6 8V6A4 4 0 0 1 14 6V8 M10 12V14",
        ink,
        13.,
    ))
}
