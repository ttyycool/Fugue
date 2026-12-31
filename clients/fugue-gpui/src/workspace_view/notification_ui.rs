use super::*;

macro_rules! art {
    ($name:literal,$dark:expr) => {
        if $dark {
            include_bytes!(concat!("../../assets/settings/", $name, "-dark.png")).as_slice()
        } else {
            include_bytes!(concat!("../../assets/settings/", $name, "-light.png")).as_slice()
        }
    };
}

pub(super) fn icon(tab: SettingsTab, dark: bool) -> gpui::AnyElement {
    let size = if matches!(tab, SettingsTab::Activity(_)) {
        28.
    } else {
        20.
    };
    sized_icon(tab, dark, size)
}
pub(super) fn sized_icon(tab: SettingsTab, dark: bool, size: f32) -> gpui::AnyElement {
    let bytes = match tab {
        SettingsTab::AgentsGeneral => include_bytes!("../../assets/settings/General.svg").as_slice(),
        SettingsTab::Server => include_bytes!("../../assets/settings/Server.svg").as_slice(),
        SettingsTab::Search => include_bytes!("../../assets/settings/Search.svg").as_slice(),
        SettingsTab::Interface | SettingsTab::PaneBehavior => art!("Interface", dark),
        SettingsTab::Themes => art!("Themes", dark),
        SettingsTab::Terminal | SettingsTab::AdvancedFont => art!("Terminal", dark),
        SettingsTab::Schedules => return super::server_ui::schedule_icon(size).into_any_element(),
        SettingsTab::Integrations | SettingsTab::AgentCommands => art!("Integrations", dark),
        SettingsTab::Shortcuts => art!("Shortcuts", dark),
        SettingsTab::Notifications => art!("Notifications", dark),
        SettingsTab::Developer => art!("Developer", dark),
        SettingsTab::RemoteHosts => art!(
            "../../../../shared/resources/SettingsArt/SettingsIconRemote",
            dark
        ),
        SettingsTab::Activity(Status::Working) => art!("NotiProgress", dark),
        SettingsTab::Activity(Status::Blocked) => art!("NotiBlocked", dark),
        SettingsTab::Activity(Status::Error) => art!("NotiError", dark),
        SettingsTab::Activity(Status::Done) => art!("NotiDone", dark),
    };
    super::settings_art::artwork(bytes, size).into_any_element()
}

impl FugueWorkspace {
    fn notify_toggle(
        &self,
        status: Option<Status>,
        channel: Option<Channel>,
        cx: &mut Context<Self>,
    ) -> impl IntoElement {
        let t = self.theme();
        let prefs = &self.prefs.notifications;
        let (name, on) = match (status, channel) {
            (Some(s), None) => ("Enable status", prefs.policy(s).enabled),
            (Some(s), Some(ch)) => (ch.label(), prefs.policy(s).channels[ch as usize]),
            (None, Some(ch)) => (
                if ch == Channel::Sound {
                    "Play sounds"
                } else {
                    ch.label()
                },
                prefs.channels[ch as usize],
            ),
            _ => unreachable!(),
        };
        let heading = status.filter(|_| channel.is_none());
        let rule = match (status, channel) {
            (_, None) => false,
            (Some(_), Some(Channel::Badge)) => false,
            (Some(s), Some(Channel::Sound)) => prefs.policy(s).sound_picker_visible(),
            (None, Some(Channel::Sound)) => false,
            _ => true,
        };
        div()
            .id(name)
            .min_h(px(if heading.is_some() {
                46.
            } else if rule {
                39.
            } else {
                38.
            }))
            .flex()
            .items_center()
            .gap(px(10.))
            .when(rule, |d| d.border_b_1().border_color(t.fg_alpha(0.07)))
            .when_some(heading, |d, s| {
                d.child(icon(SettingsTab::Activity(s), t.dark))
            })
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .child(self.tr(name))
                    .when_some(heading, |d, s| {
                        d.py(px(6.5)).child(
                            div()
                                .mt(px(2.))
                                .text_size(px(11.))
                                .line_height(px(14.))
                                .text_color(t.secondary)
                                .child(self.tr(s.detail())),
                        )
                    }),
            )
            .child(self.settings_switch(
                name,
                on,
                true,
                cx.listener(move |this, _, _, cx| {
                    this.prefs.notifications.toggle(status, channel);
                    this.interface.menu = None;
                    this.prefs.save();
                    cx.notify();
                }),
            ))
    }

    fn sound_row(&self, status: Status, cx: &Context<Self>) -> impl IntoElement {
        let t = self.theme();
        let play = self.tr("Play");
        div().h(px(42.)).flex().items_center().gap(px(8.))
            .child(div().flex_1().child(self.tr("Sound")))
            .child(self.picker(interface_ui::Picker::Sound(status), cx))
            .child(self.settings_action("preview-activity-sound", play.into(), cx.listener(move |this, _, _, _| {
                    let policy = this.prefs.notifications.policy(status);
                    if this.settings_page == SettingsTab::Activity(status) && policy.sound_picker_visible() {
                        crate::notifications::play(policy.tone);
                    }
                }))
                .size(px(24.)).flex().items_center().justify_center()
                .child(server_ui::svg_image(format!(
                    r##"<svg xmlns="http://www.w3.org/2000/svg" width="26" height="28" viewBox="0 0 13 14"><path fill="#{:06x}" d="M1 2Q1 .3 2.6 1.2L11.4 6Q13 7 11.4 8L2.6 12.8Q1 13.7 1 12Z"/></svg>"##,
                    crate::theme::hex(t.foreground)
                ).into_bytes()).w(px(13.)).h(px(14.))))
    }

    pub(super) fn render_notifications(
        &self,
        status: Option<Status>,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        let t = self.theme();
        let prefs = &self.prefs.notifications;
        let root = div()
            .when(!self.prefs.language.is_chinese(), |d| {
                d.font_family("Segoe UI Variable Small")
            })
            .text_size(px(if self.prefs.language.is_chinese() {
                13.
            } else {
                13.25
            }))
            .line_height(px(17.))
            .text_color(t.foreground)
            .pt(px(10.));
        let card = || div().rounded(px(12.)).px(px(10.)).bg(t.settings_group_fill());
        let title = |label| self.settings_group_title(label).pl(px(10.)).h(px(20.));
        let sub = |text: String| {
            div()
                .text_size(px(11.))
                .line_height(px(14.))
                .text_color(t.secondary)
                .child(text)
        };
        if let Some(s) = status {
            let p = prefs.policy(s);
            return root
                .child(card().child(self.notify_toggle(Some(s), None, cx)))
                .when(p.enabled, |d| {
                    d.child(
                        card().mt(px(10.)).children(
                            [Channel::Tabs, Channel::Notifications, Channel::Badge]
                                .into_iter()
                                .map(|ch| self.notify_toggle(Some(s), Some(ch), cx)),
                        ),
                    )
                    .child(
                        card()
                            .mt(px(10.))
                            .child(self.notify_toggle(Some(s), Some(Channel::Sound), cx))
                            .when(p.sound_picker_visible(), |c| c.child(self.sound_row(s, cx))),
                    )
                })
                .into_any_element();
        }
        use crate::palette_options::Switch;
        let channels = Channel::ALL
            .into_iter()
            .map(|ch| self.notify_toggle(None, Some(ch), cx))
            .collect::<Vec<_>>();
        let option =
            |label: &'static str, on: bool, toggle: Switch, caption: Option<&'static str>| {
                div()
                    .id(label)
                    .flex()
                    .items_center()
                    .justify_between()
                    .gap(px(8.))
                    .h(px(if caption.is_some() { 51. } else { 39. }))
                    .child(
                        div()
                            .flex_1()
                            .min_w_0()
                            .child(self.tr(label))
                            .when_some(caption, |d, hint| {
                                d.child(div().mt(px(2.)).child(sub(self.tr(hint).into())))
                            }),
                    )
                    .child(self.settings_switch(
                        label,
                        on,
                        true,
                        cx.listener(move |v, _, _, cx| {
                            toggle.toggle(&mut v.prefs);
                            v.prefs.save();
                            cx.notify();
                        }),
                    ))
            };
        let labels = [
            "top left",
            "top center",
            "top right",
            "bottom left",
            "bottom center",
            "bottom right",
        ];
        let position = prefs.position.min(5) as usize;
        root.child(self.anchor("notification-position", title("In-App Notifications")))
            .child(
                card()
                    .mt(px(8.))
                    .h(px(82.))
                    .flex()
                    .items_center()
                    .justify_between()
                    .child(
                        div().child(self.tr("Notification position")).child(sub(self
                            .tr("Displayed %@")
                            .replace("%@", self.tr(labels[position])))),
                    )
                    .child(
                        div()
                            .w(px(112.))
                            .h(px(64.))
                            .rounded(px(9.))
                            .bg(hsla(0., 0., 1., 0.5))
                            .relative()
                            .child(div().absolute().inset_0().rounded(px(9.)).border_1()
                                .border_color(t.fg_alpha(0.035)))
                            .children(labels.into_iter().enumerate().map(|(i, label)| {
                                let selected = position == i;
                                let help = self.tr(label);
                                let help = if self.prefs.language.is_chinese() { help.to_owned() }
                                    else { help[..1].to_uppercase() + &help[1..] };
                                // AppKit's 33 by 20 hit target surrounds a 28 by 14 capsule.
                                self.settings_action(label, help.into(), cx.listener(move |this, _, _, cx| {
                                    this.prefs.notifications.position = i as u8;
                                    this.prefs.save();
                                    cx.notify();
                                }))
                                    .absolute().left(px(2.5 + (i % 3) as f32 * 37.))
                                    .top(px(if i < 3 { 3. } else { 41. }))
                                    .w(px(33.)).h(px(20.)).flex().items_center().justify_center()
                                    .child(div().w(px(28.)).h(px(14.)).rounded_full()
                                        .bg(if selected { t.accent_solid } else { hsla(0.,0.,0.,0.04) })
                                        .flex().items_center().justify_center()
                                        .when(selected, |d| d.child(server_ui::svg_image(
                                            br#"<svg xmlns="http://www.w3.org/2000/svg" width="18" height="18" viewBox="0 0 9 9"><path d="M1.2 4.6L3.7 7.1 7.7 1.6" fill="none" stroke="white" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"/></svg>"#.to_vec()
                                        ).size(px(9.)))))
                            })),
                    ),
            )
            .child(
                div()
                    .mt(px(28.))
                    .child(self.anchor("program-activity", title("Program Activity")))
                    .child(
                        div().pl(px(10.)).h(px(16.)).child(sub(self
                            .tr("How status from processes and agents is handled")
                            .into())),
                    ),
            )
            .child(card().mt(px(8.)).children(channels))
            .child(
                card()
                    .mt(px(10.))
                    .children(Status::ALL.into_iter().map(|s| {
                        let p = prefs.policy(s);
                        let summary = if p.enabled {
                            Channel::ALL
                                .into_iter()
                                .filter(|ch| p.channels[*ch as usize])
                                .map(|ch| self.tr(ch.short()))
                                .collect::<Vec<_>>()
                                .join(self.tr(", "))
                        } else {
                            self.tr("Disabled").into()
                        };

                        let text = self.tr("Opens %@ settings").replace("%@", self.tr(s.name()));
                        self.settings_action(s.name(), text.into(), cx.listener(move |this, _, _, cx| {
                            this.open_settings_page(SettingsTab::Activity(s));
                            cx.notify();
                        }))
                            .h(px(45.))
                            .flex()
                            .gap(px(10.))
                            .items_center()
                            .when(s != Status::Done, |d| {
                                d.border_b_1().border_color(t.fg_alpha(0.07))
                            })
                            .child(icon(SettingsTab::Activity(s), t.dark))
                            .child(div().flex_1().min_w_0().child(self.tr(s.name())).child(sub(summary).mt(px(2.))))
                            .child(div().text_color(t.fg_alpha(0.25)).child(crate::chrome::chevron("right", 10.)))
                    })),
            )
            .child(
                card()
                    .mt(px(10.))
                    .child(
                        div()
                            .border_b_1()
                            .border_color(t.fg_alpha(0.07))
                            .child(option(
                                "Include idle processes in activity",
                                prefs.include_idle_processes,
                                Switch::Idle,
                                None,
                            )),
                    )
                    .child(option(
                        "Show each process in tabs",
                        prefs.show_processes_in_activity,
                        Switch::Processes,
                        None,
                    )),
            )
            .child(
                div()
                    .mt(px(28.))
                    .child(self.anchor("terminal-notifications", title("System Notifications"))),
            )
            .child(card().mt(px(8.)).child(option(
                "Terminal notifications",
                prefs.terminal_notifications,
                Switch::TerminalNotifications,
                Some("Programs can send notifications with OSC 9 or OSC 777"),
            )))
            .child(
                div().mt(px(8.)).pl(px(10.)).child(
                    div()
                        .id("open-notification-settings")
                        .cursor_pointer()
                        .text_size(px(11.))
                        .text_color(t.accent_solid)
                        .child(self.tr("Open Notifications Settings…"))
                        .on_click(|_, _, cx| cx.open_url("ms-settings:notifications")),
                ),
            )
            .into_any_element()
    }

    pub(super) fn status_notice(&self, window: &mut Window) -> Option<gpui::AnyElement> {
        let (text, start) = self.status_toast.as_ref()?;
        let t = self.theme();
        let age = start.elapsed().as_secs_f32();
        let position = self.prefs.notifications.position.min(5);
        let opacity = if crate::config::reduce_motion() {
            1.
        } else {
            (age / 0.14).min((3. - age) / 0.2).clamp(0., 1.)
        };
        if opacity < 1. {
            window.request_animation_frame();
        }
        Some(
            div()
                .absolute()
                .left_0()
                .right_0()
                .flex()
                .px(px(14.))
                .opacity(opacity)
                .when(position < 3, |d| d.top(px(55.)))
                .when(position >= 3, |d| d.bottom(px(14.)))
                .when(position % 3 == 1, |d| d.justify_center())
                .when(position % 3 == 2, |d| d.justify_end())
                .child(
                    div()
                        .px(px(12.))
                        .py(px(8.))
                        .rounded(px(10.))
                        .bg(t.raised_surface)
                        .shadow_lg()
                        .text_size(px(13.))
                        .child(text.clone()),
                )
                .into_any_element(),
        )
    }
}
