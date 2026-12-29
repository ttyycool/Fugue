//! Permanent Web Shell link, browser sessions and relay status.
use super::*;

#[derive(Default)]
pub(super) struct WebPanel {
    pub(super) reveal: bool,
    pub(super) qr: bool,
    qr_position: std::rc::Rc<std::cell::Cell<QrPosition>>,
    pub(super) error: Option<String>,
    #[cfg(feature = "visual-tests")]
    test_copy: Option<String>,
    pub(super) note: Option<&'static str>,
    pub(super) copied: Option<Instant>,
    selected: Option<(LinkText, String)>,
    lines: [settings_line::Line; 2],
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum LinkText {
    Address,
    Relay,
}

#[derive(Default, Clone, Copy)]
enum QrPosition {
    #[default]
    Idle,
    Reveal,
    Moved { from: gpui::Pixels, to: gpui::Pixels },
}

impl WebPanel {
    pub(super) fn show_qr(&mut self, show: bool, scroll: &gpui::ScrollHandle) {
        self.qr = show;
        if show {
            self.qr_position.set(QrPosition::Reveal);
        } else if let QrPosition::Moved { from, to } = self.qr_position.take() {
            let mut offset = scroll.offset();
            // Restore only the automatic movement. Respect any manual scroll.
            if (offset.y - to).abs() < px(1.) {
                offset.y = from;
                scroll.set_offset(offset);
            }
        }
    }

    fn qr_card(&self, card: gpui::Div, scroll: gpui::ScrollHandle) -> gpui::Div {
        let position = self.qr_position.clone();
        card.relative().child(gpui::canvas(
            |_, _, _| (),
            move |rect, _, window, _| {
                if !matches!(position.get(), QrPosition::Reveal) { return; }
                position.set(QrPosition::Idle);
                let view = scroll.bounds();
                let overflow = rect.bottom() + px(6.) - view.bottom();
                if overflow <= px(0.) { return; }
                let mut offset = scroll.offset();
                let from = offset.y;
                offset.y -= overflow.min((rect.top() - view.top()).max(px(0.)));
                position.set(QrPosition::Moved { from, to: offset.y });
                scroll.set_offset(offset);
                window.request_animation_frame();
            },
        ).absolute().inset_0())
    }

    pub(super) fn deselect(&mut self) {
        if let Some((which, _)) = self.selected.take() {
            self.lines[which as usize].focus("", false);
        }
    }
    fn begin_selection(&mut self, which: LinkText, text: &str) {
        if self.selected.as_ref().is_some_and(|(id, old)| *id == which && old == text) {
            // Shift-click extends from the existing anchor.
            return;
        }
        self.deselect();
        self.selected = Some((which, text.to_owned()));
    }
    fn reconcile(&mut self, current: Option<String>) -> Option<(LinkText, String)> {
        let (which, original) = self.selected.as_ref()?;
        if current.as_ref() != Some(original) {
            self.deselect();
            return None;
        }
        Some((*which, current?))
    }
    pub(super) fn hide(&mut self, scroll: &gpui::ScrollHandle) {
        self.deselect();
        self.reveal = false;
        self.show_qr(false, scroll);
    }
    pub(super) fn copy(&mut self, url: String, cx: &mut Context<FugueWorkspace>) {
        #[cfg(feature = "visual-tests")]
        if std::env::var_os("FUGUE_GPUI_DEV_DIR").is_some() {
            self.test_copy = Some(url);
            self.copy_notice(cx);
            return;
        }
        cx.write_to_clipboard(ClipboardItem::new_string(url));
        self.copy_notice(cx);
    }
    fn copy_notice(&mut self, cx: &mut Context<FugueWorkspace>) {
        self.note = Some("Copied permanent Web Shell URL to clipboard.");
        let start = Instant::now();
        self.copied = Some(start);
        cx.spawn(async move |weak, cx| {
            cx.background_executor().timer(Duration::from_secs(2)).await;
            let _ = weak.update(cx, |this, cx| {
                let copied = &mut this.services.web_panel.copied;
                if *copied == Some(start) {
                    *copied = None;
                    cx.notify();
                }
            });
        })
        .detach();
    }
}

impl State {
    pub(super) fn can_change_web(&self) -> bool {
        !self.unavailable() && self.web_change.is_none() && !self.web_commands.running
    }

    pub(super) fn begin_web_change(&mut self) {
        self.web_change = Some(Instant::now());
        self.web_commands.cancel_scan();
    }

    pub(super) fn finish_web_change(
        &mut self,
        generation: u64,
        rotated: bool,
        result: anyhow::Result<ResultData>,
    ) {
        self.web_change = None;
        let same_page = self.generation == generation;
        let error = match result {
            Ok(ResultData::Web(web, error)) => {
                self.accept_web(web, rotated && same_page && error.is_none());
                error
            }
            Err(error) => Some(error.to_string()),
            _ => unreachable!("expected Web Shell status"),
        };
        if same_page {
            self.web_panel.error = error;
        }
    }

    // Agent and Feishu operations also return a Web Shell snapshot. An
    // older snapshot must not put a rotated URL back on screen or into QR.
    pub(super) fn merge_report(&mut self, mut report: Report, revision: u64) {
        if revision != self.web_revision || self.web_change.is_some() {
            if let Some(current) = self.report.take() {
                // Keep the newer URL and the UI that belongs to it, including
                // selection, QR scroll position and the confirmation note.
                report.web = current.web;
                self.report = Some(report);
            } else {
                // Closing Settings dropped the retained report during the
                // request. Re-read on the next render instead of reviving it.
                self.loaded = None;
            }
            return;
        }
        fn address(w: &Web) -> (bool, Option<&str>) {
            (w.enabled, w.url.as_deref())
        }
        if self.web().map(address) != report.web.as_ref().ok().map(address) {
            self.web_panel.hide(&self.scroll);
            self.web_panel = Default::default();
        }
        self.web_commands.observed(report.web.as_ref().ok());
        self.report = Some(report);
    }

    pub(super) fn accept_web(&mut self, web: Web, rotated: bool) {
        self.web_revision = self.web_revision.wrapping_add(1);
        self.web_commands.observed(Some(&web));
        self.web_panel.hide(&self.scroll);
        self.web_panel = Default::default();
        if rotated {
            self.web_panel.note =
                Some("Permanent URL rotated and previous browser sessions disconnected.");
        }
        if let Some(report) = &mut self.report {
            report.web = Ok(web);
        }
    }
}

impl FugueWorkspace {
    fn web_text(&self, web: &Web, which: LinkText) -> String {
        match which {
            LinkText::Relay => web.relay_text(self.prefs.language),
            LinkText::Address => match &web.url {
                None => self.tr("Unavailable").to_owned(),
                Some(full) if self.services.web_panel.reveal => full.clone(),
                Some(_) => web.masked(),
            },
        }
    }

    // The permanent URL can stay the same while the relay switches state
    // or a new display_url arrives. Selection offsets belong to the label
    // that was painted at mouse-down, including its masking and language.
    pub(super) fn reconcile_web_text(&mut self) -> Option<(LinkText, String)> {
        let which = self.services.web_panel.selected.as_ref()?.0;
        let current = self.services.web().map(|web| self.web_text(web, which));
        self.services.web_panel.reconcile(current)
    }

    pub(in crate::workspace_view) fn drag_web_text(&mut self, e: &MouseMoveEvent) -> bool {
        let Some((which, text)) = self.reconcile_web_text() else {
            return false;
        };
        self.services.web_panel.lines[which as usize].drag(&text, e)
    }
    pub(in crate::workspace_view) fn release_web_text(&mut self) {
        if let Some((which, _)) = &self.services.web_panel.selected {
            self.services.web_panel.lines[*which as usize].release();
        }
    }
    pub(super) fn web_key(&mut self, key: &gpui::Keystroke, cx: &mut Context<Self>) -> bool {
        let Some((which, mut text)) = self.reconcile_web_text() else {
            return false;
        };
        let panel = &mut self.services.web_panel;
        match key.key.as_str() {
            "escape" => panel.deselect(),
            "a" | "c" if key.modifiers.control => {
                panel.lines[which as usize].key(&mut text, key, false, cx);
            }
            "left" | "right" | "home" | "end" if !key.modifiers.alt => {
                panel.lines[which as usize].key(&mut text, key, false, cx);
            }
            _ => return false,
        }
        cx.notify();
        true
    }

    fn link_label(&self, web: &Web, which: LinkText, cx: &mut Context<Self>) -> impl IntoElement {
        let text = self.web_text(web, which);
        let t = self.theme();
        let color = if which == LinkText::Address {
            t.foreground
        } else {
            t.secondary
        };
        let line = &self.services.web_panel.lines[which as usize];
        let wrap = which == LinkText::Relay
            && (web
                .relay_public_url
                .as_deref()
                .is_some_and(|url| !url.is_empty())
                || self.settings_split.content() < 454.
                || text.chars().count() > 56);
        div()
            .id(("web-field", which as usize))
            .w_full()
            .min_w_0()
            .h(px(if wrap { 30. } else { 16. }))
            .overflow_hidden()
            .when(which == LinkText::Address, |d| d.font_family("Consolas"))
            .cursor_text()
            .child(line.readonly_label(&text, 11., color, t.accent_solid.opacity(0.3), gpui::TextAlign::Left))
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(move |this, e: &MouseDownEvent, _, cx| {
                    if !this.services.web().is_some_and(|w| this.web_text(w, which) == text) {
                        return;
                    }
                    this.search.blur();
                    let s = &mut this.services;
                    s.focus = None;
                    let panel = &mut s.web_panel;
                    panel.begin_selection(which, &text);
                    panel.lines[which as usize].down(&text, e);
                    cx.notify();
                }),
            )
            .on_mouse_down_out(cx.listener(move |this, _, _, cx| {
                let panel = &mut this.services.web_panel;
                if panel.selected.as_ref().is_some_and(|s| s.0 == which) {
                    panel.deselect();
                    cx.notify();
                }
            }))
    }

    fn web_button(
        &self,
        id: &'static str,
        label: &'static str,
        action: Action,
        enabled: bool,
        cx: &mut Context<Self>,
    ) -> impl IntoElement {
        let t = self.theme();
        let primary = matches!(action, Action::Copy);
        let qr = matches!(action, Action::Qr);
        let ink = if primary {
            t.accent_on_solid
        } else {
            t.foreground
        };
        div()
            .id(id)
            .h(px(22.))
            .flex()
            .items_center()
            .justify_center()
            .gap(px(5.))
            .px(px(9.))
            .rounded(px(6.))
            .text_size(px(11.5))
            .whitespace_nowrap()
            .flex_shrink_0()
            .bg(if primary {
                t.accent_solid
            } else {
                t.fg_alpha(0.07)
            })
            .text_color(ink)
            .when(!enabled, |d| d.opacity(0.45))
            .when(enabled, |d| {
                d.cursor_pointer()
                    .hover(|d| d.opacity(0.83))
                    .active(|d| d.opacity(0.64))
                    .on_click(
                        cx.listener(move |this, _, _, cx| this.service_action(action.clone(), cx)),
                    )
            })
            .when(primary, |d| {
                d.child(about::copy_symbol(
                    self.services.web_panel.copied.is_some(),
                    ink,
                ))
            })
            .when(qr, |d| d.child(qr_symbol(ink)))
            .child(self.tr(label))
    }

    pub(super) fn web_panel(&self, web: &Web, cx: &mut Context<Self>) -> gpui::Div {
        let t = self.theme();
        let panel = &self.services.web_panel;
        let color = match web.label() {
            "Off" => 0,
            "Relay connected" | "Ready (LAN)" | "Ready (this PC only)" => 0x40ba63,
            "Relay connection failed" => 0xe45646,
            _ => 0xef9e35,
        };
        let mut card = self.panel().child(self.toggle(
            "Permanent Web Shell URL",
            "Open your Fugue workspace from any browser or phone with a persistent link. Works independently of Feishu.",
            web.enabled,
            Action::Web(!web.enabled),
            66.,
            cx,
        ));
        if web.enabled {
            let available = web.url.is_some();
            let help = self.tr(if panel.reveal {
                "Hide access token"
            } else {
                "Show full URL"
            });
            let rule = || div().h(px(1.)).bg(t.fg_alpha(0.09));
            let address = div()
                .flex()
                .items_center()
                .h(px(34.))
                .px(px(8.))
                .gap(px(6.))
                .rounded(px(6.))
                .bg(t.surface)
                .border_1()
                .border_color(t.fg_alpha(0.14))
                .child(
                    div()
                        .flex_1()
                        .min_w_0()
                        .child(self.link_label(web, LinkText::Address, cx)),
                )
                .child(
                    self.service_eye("web-eye", panel.reveal, Action::Reveal, true, cx)
                        .tooltip(move |_, cx| update_notice::detail(help, t, cx)),
                );
            let buttons = div()
                .flex()
                .items_center()
                .gap(px(8.))
                .flex_wrap()
                .child(self.web_button(
                    "web-copy",
                    if panel.copied.is_some() {
                        "Copied ✓"
                    } else {
                        "Copy URL"
                    },
                    Action::Copy,
                    available,
                    cx,
                ))
                .child(self.web_button(
                    "web-qr",
                    if panel.qr { "Hide QR" } else { "QR Code" },
                    Action::Qr,
                    available,
                    cx,
                ))
                .child(self.web_button(
                    "web-open",
                    "Open in Browser",
                    Action::Open(web.url.clone().unwrap_or_default()),
                    available,
                    cx,
                ))
                .child(div().flex_1().min_w(px(4.)))
                .child(self.web_button(
                    "web-rotate",
                    "Reset Link",
                    Action::Rotate,
                    self.services.can_change_web(),
                    cx,
                ));
            let section = div()
                .flex().flex_col().py(px(10.)).gap(px(10.))
                .child(address).child(buttons)
                .when_some(web.url.as_deref().filter(|_| panel.qr), |d, full| {
                    let instructions = self.tr("Opens your live Fugue workspace and saves a 30-day session cookie. Add to Home Screen for a full-screen Web Shell.");
                    let code = link_qr::Tile::Web.render(full, t.fg_alpha(0.14));
                    let title = div().text_size(px(12.5)).font_weight(FontWeight::SEMIBOLD)
                        .child(self.tr("Scan on your phone or tablet"));
                    d.child(panel.qr_card(div().rounded(px(10.)).p(px(10.)).bg(t.fg_alpha(0.03))
                        .flex().items_center().gap(px(14.)).child(code)
                        .child(div().flex_1().min_w_0().flex().flex_col().gap(px(6.))
                            .child(title).child(self.detail(instructions))), self.services.scroll.clone()))
                })
                .child(self.detail(web.sessions(self.prefs.language)));
            let relay = div()
                .flex()
                .items_center()
                .py(px(10.))
                .gap(px(12.))
                .child(
                    div()
                        .flex_1()
                        .min_w_0()
                        .child(div().line_height(px(16.)).child(self.tr("Relay")))
                        .child(self.link_label(web, LinkText::Relay, cx)),
                )
                .child(self.web_button(
                    "web-remote",
                    "Configure in Remote Hosts…",
                    Action::Go(ServiceLink::WebRelay),
                    true,
                    cx,
                ));
            card = card.child(rule()).child(section).child(rule()).child(relay);
        }
        div()
            .child(self.heading("Web Shell", Some((web.label(), color))))
            .child(card)
            .when_some(panel.error.clone(), |d, msg| {
                d.child(
                    self.detail(msg)
                        .mt(px(10.))
                        .px(px(10.))
                        .text_color(rgb(0xe45646)),
                )
            })
            .when_some(panel.note, |d, note| {
                d.child(self.detail(self.tr(note)).mt(px(10.)).px(px(10.)))
            })
    }
}

pub(super) fn qr_symbol(ink: Hsla) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |b, _, w, _| {
            for (i, row) in [
                0b11100111, 0b10100101, 0b11110111, 0b00001000, 0b01010101, 0b11101101, 0b10101010,
                0b11100111,
            ]
            .into_iter()
            .enumerate()
            {
                for j in 0..8 {
                    if row & (1 << j) != 0 {
                        w.paint_quad(gpui::fill(
                            gpui::Bounds::new(
                                b.origin + gpui::point(px(j as f32 * 1.5), px(i as f32 * 1.5)),
                                gpui::size(px(1.5), px(1.5)),
                            ),
                            ink,
                        ));
                    }
                }
            }
        },
    )
    .size(px(12.))
}

#[cfg(all(windows, feature = "visual-tests"))]
impl FugueWorkspace {
    #[cfg(debug_assertions)]
    pub(in crate::workspace_view) fn fixture_relay_rect(&self) -> gpui::Bounds<gpui::Pixels> {
        self.services.web_panel.lines[1].label_rect(2, false)
    }
    pub(in crate::workspace_view) fn fixture_web(&mut self, state: &str) {
        let s = &mut self.services;
        let p = &s.web_panel;
        let w = s.web().unwrap();
        match state {
            "off" => assert!(!w.enabled && !p.qr && !p.reveal && s.web_change.is_none()),
            "reject-next" => s.fixture_web_failure = true,
            "late-refresh" => {
                assert!(p.note.is_some() && s.web_change.is_none());
                s.merge_report(Report::empty(), s.web_revision.wrapping_sub(1));
            }
            "rejected" => {
                assert!(!w.enabled && s.web_change.is_none() && p.error.is_some());
                assert!(s.error.is_none() && s.allows_action(&Action::Web(true)));
            }
            "enabling" | "rotating" | "disabling" => {
                assert_eq!(w.enabled, state != "enabling");
                assert!(s.web_change.is_some() && !s.loading && p.error.is_none());
                assert!(!s.allows_action(&Action::Web(!w.enabled)) && !s.allows_action(&Action::Rotate));
                assert!(s.allows_action(&Action::ToggleAgents(true)));
                assert!(s.allows_action(&Action::ClearNaming(true)));
            }
            "enabled" => assert!(w.enabled && !p.qr && !p.reveal),
            "revealed" => assert!(p.reveal),
            "selected" => assert_eq!(p.lines[0].selected(&w.masked()), 0..w.masked().len()),
            "drag" => assert!(!p.lines[0].selected(&w.masked()).is_empty()),
            "qr" => assert!(p.qr),
            "private" => assert!(!p.qr && !p.reveal && p.selected.is_none()),
            "relay-refresh" | "relay-replace" => {
                let mut report = Report::empty();
                let mut web = Web {
                    enabled: w.enabled,
                    url: w.url.clone(),
                    relay_state: w.relay_state.clone(),
                    relay_public_url: w.relay_public_url.clone(),
                    active_sessions: w.active_sessions + 1,
                    ..Default::default()
                };
                if state == "relay-replace" {
                    web.relay_state = Some("reconnecting".into());
                    web.relay_public_url = None;
                }
                report.web = Ok(web);
                s.merge_report(report, s.web_revision);
            }
            "relay-deselected" => {
                assert!(p.selected.is_none());
                assert!(p.lines[1].selected(&w.relay_text(self.prefs.language)).is_empty());
            }
            "relay-selection" => {
                let text = w.relay_text(self.prefs.language);
                let selected = p.lines[1].selected(&text);
                assert!(
                    selected.start < 5 && selected.end > 35,
                    "Expected two rows: {selected:?}"
                );
            }
            "copied" | "expired" => {
                assert!(w.url.is_some() && p.test_copy == w.url);
                assert_eq!(p.copied.is_some(), state == "copied");
                assert!(p.note.is_some());
            }
            "rotated" => assert!(
                p.note.is_some()
                    && !p.reveal
                    && !p.qr
                    && w.url.as_deref().unwrap().ends_with("rotated-fixture")
            ),
            _ => {
                let mut web = Web {
                    enabled: true,
                    url: Some("https://example.invalid/w?token=test-only".into()),
                    ..Default::default()
                };
                match state {
                    "starting" => web.url = None,
                    "local" => {
                        web.via = Some("loopback".into());
                        web.active_sessions = 1;
                    }
                    "relay" | "dark" | "zh" => {
                        web.relay_state = Some("connected".into());
                        web.relay_public_url = Some("https://relay.example.invalid".into());
                        web.active_sessions = 3;
                        web.url = Some(format!(
                            "https://relay.example.invalid/{}/w?token=test-only",
                            "long-route-".repeat(5)
                        ));
                    }
                    "retry" => web.relay_state = Some("reconnecting: retrying".into()),
                    "failed" => web.relay_state = Some("failed: timeout".into()),
                    "disconnected" => web.relay_state = Some("disconnected".into()),
                    _ => panic!("unexpected web fixture"),
                }
                self.prefs.dark_mode = state == "dark";
                self.prefs.language = if state == "zh" {
                    Language::SimplifiedChinese
                } else {
                    Language::English
                };
                s.accept_web(web, false);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn active(url: &str) -> Web {
        Web { enabled: true, url: Some(url.to_owned()), ..Default::default() }
    }

    #[test]
    fn shift_click_keeps_the_anchor_only_within_the_same_label() {
        let mut panel = WebPanel::default();
        let label = "relay label";
        panel.begin_selection(LinkText::Relay, label);
        panel.lines[1].focus(label, false);
        panel.lines[1].move_key(label, "left", false, true);
        panel.begin_selection(LinkText::Relay, label);
        assert_eq!(panel.lines[1].selected(label), label.len()-1..label.len());
        panel.begin_selection(LinkText::Address, label);
        assert!(panel.lines[1].selected(label).is_empty());
    }

    #[test]
    fn selection_survives_only_unchanged_visible_text() {
        for (which, original, changed) in [
            (LinkText::Address, "https://example.invalid/?token=••••", Some("https://example.invalid/?token=fixture")),
            (LinkText::Relay, "中继已连接", Some("Reconnecting…")),
            (LinkText::Relay, "Connecting…", None),
        ] {
            let mut panel = WebPanel::default();
            panel.selected = Some((which, original.into()));
            panel.lines[which as usize].focus(original, true);
            assert!(panel.reconcile(Some(original.into())).is_some());
            assert_eq!(panel.lines[which as usize].selected(original), 0..original.len());
            assert!(panel.reconcile(changed.map(str::to_owned)).is_none());
            assert!(panel.selected.is_none());
            assert!(panel.lines[which as usize].selected(original).is_empty());
        }
    }

    #[test]
    fn writes_lock_only_web_changes_and_never_finish_an_unrelated_read() {
        let mut s = State { report: Some(Report::empty()), ..Default::default() };
        s.accept_web(active("first"), false);
        s.begin_web_change();
        assert!(!s.allows_action(&Action::Web(false)));
        assert!(!s.allows_action(&Action::Rotate));
        assert!(s.allows_action(&Action::ToggleAgents(true)));
        assert!(s.allows_action(&Action::Qr));
        s.loading = true;
        s.finish_web_change(s.generation, true, Ok(ResultData::Web(active("second"), None)));
        assert!(s.loading && s.web_change.is_none());
        assert!(s.allows_action(&Action::Web(false)) && s.allows_action(&Action::Copy));
        assert!(s.web_panel.note.is_some());
        assert_eq!(s.web().unwrap().url.as_deref(), Some("second"));
    }

    #[test]
    fn stale_snapshot_cannot_restore_a_previous_url_or_clear_the_notice() {
        let mut s = State { report: Some(Report::empty()), ..Default::default() };
        s.accept_web(active("old"), false);
        let revision = s.web_revision;
        s.begin_web_change();
        s.merge_report(Report::empty(), revision);
        assert_eq!(s.web().unwrap().url.as_deref(), Some("old"));
        s.finish_web_change(s.generation, true, Ok(ResultData::Web(active("new"), None)));
        let mut old = Report::empty();
        old.web = Ok(active("old"));
        s.merge_report(old, revision);
        assert_eq!(s.web().unwrap().url.as_deref(), Some("new"));
        assert!(s.web_panel.note.is_some());
        s.merge_report(Report::empty(), s.web_revision);
        assert!(!s.web().unwrap().enabled && s.web_panel.note.is_none());

        s.report = None;
        s.loaded = Some(Instant::now());
        s.merge_report(Report::empty(), revision);
        assert!(s.report.is_none() && s.loaded.is_none());
    }

    #[test]
    fn failed_write_uses_retained_status_and_scopes_error_to_originating_page() {
        let mut s = State { report: Some(Report::empty()), ..Default::default() };
        let rejected = || Ok(ResultData::Web(active("kept"), Some("rejected".into())));
        s.begin_web_change();
        s.finish_web_change(s.generation, true, rejected());
        assert_eq!(s.web_panel.error.as_deref(), Some("rejected"));
        assert!(s.web_panel.note.is_none() && s.error.is_none());
        assert_eq!(s.web().unwrap().url.as_deref(), Some("kept"));
        let origin = s.generation;
        s.begin_web_change();
        s.leave();
        s.finish_web_change(origin, true, rejected());
        assert!(s.web_panel.error.is_none() && s.web_panel.note.is_none());
        assert!(s.can_change_web());
        s.begin_web_change();
        s.disconnected();
        assert!(s.web_change.is_none() && !s.can_change_web());
    }
}

#[cfg(all(windows, test))]
#[test]
#[ignore = "requires FUGUE_TEST_SERVER pointing at a built local server"]
fn isolated_web_shell_roundtrip() -> anyhow::Result<()> {
    use crate::remote::runtime;
    use anyhow::anyhow;
    use serde_json::json;
    use std::os::windows::process::CommandExt;
    use std::process::{Child, Command};
    struct Disposable(Child);
    impl Drop for Disposable {
        fn drop(&mut self) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }
    let exe =
        std::env::var_os("FUGUE_TEST_SERVER").ok_or_else(|| anyhow!("set FUGUE_TEST_SERVER"))?;
    let dir = tempfile::tempdir()?;
    let pipe = format!(r"\\.\pipe\fugue-{}-server", Uuid::new_v4());
    let mut command = Command::new(exe);
    for (k, _) in std::env::vars_os() {
        if k.to_string_lossy()
            .to_ascii_uppercase()
            .starts_with("FUGUE_")
        {
            command.env_remove(k);
        }
    }
    let mut server = Disposable(
        command
            .env("FUGUE_PTY_HOLDERS", "0")
            .arg("--state-dir")
            .arg(dir.path())
            .args(["--socket", &pipe, "--http-bind", "127.0.0.1:0"])
            .creation_flags(0x08000000)
            .spawn()?,
    );
    runtime().block_on(async {
        let start = std::time::Instant::now();
        let (client, _rx) = loop {
            if let Ok(v) = FugueClient::connect_windows_pipe(&pipe).await {
                break v;
            }
            anyhow::ensure!(
                server.0.try_wait()?.is_none() && start.elapsed() < Duration::from_secs(8),
                "scratch server unavailable"
            );
            tokio::time::sleep(Duration::from_millis(80)).await;
        };
        let update =
            async |method: &str, params| match server_update(&client, method, params).await? {
                ResultData::Web(web, None) => Ok::<_, anyhow::Error>(web),
                _ => anyhow::bail!("Unexpected Web Shell response"),
            };
        let original = update("webshell.set_enabled", json!({"enabled":true})).await?;
        assert!(original.enabled && original.url.is_some());
        assert!(original.masked().ends_with("token=••••••••"));
        let next = update("webshell.rotate", json!({})).await?;
        assert!(next.url.is_some() && next.url != original.url);
        assert_eq!(next.active_sessions, 0);
        let disabled = update("webshell.set_enabled", json!({"enabled":false})).await?;
        assert!(!disabled.enabled && disabled.url.is_none());
        Ok(())
    })
}
