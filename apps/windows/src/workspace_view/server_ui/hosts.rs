use super::*;
#[path = "relay_machines.rs"]
mod relay_machines;
#[path = "mesh.rs"]
mod mesh;
#[path = "relay_refresh.rs"]
mod relay_refresh;
#[path = "relay_form.rs"]
mod relay_form;
pub(super) use relay_machines::{lock, symbol};
#[path = "host_rows.rs"]
mod rows;
pub(in crate::workspace_view) use rows::HostTarget;
#[path = "host_labels.rs"]
mod labels;
pub(super) use labels::HostLabel;
use crate::host_settings::{masked_link, Address, HostSettings, Relay};
use rows::{HostMenu, HostRemoval};

#[derive(Default)]
pub(super) struct HostPage {
    pub(super) mesh_error: Option<&'static str>,
    pub(super) report: Option<HostSettings>,
    pub(super) draft: Relay,
    // An explicitly emptied token is also an edit. After the baseline is
    // discarded we cannot infer that by comparing two empty strings.
    token_edited_offline: bool,
    fields: [settings_line::Line; 3],
    pub(super) loaded: Option<Instant>,
    pub(super) request: u64,
    pub(super) applying: Option<Instant>,
    submitted: Option<Relay>,
    deferred: Option<Field>,
    issue: Option<relay_form::Issue>,
    discovery: Option<relay_refresh::Pending>,
    validation: Option<&'static str>,
    reveal_token: bool,
    relay_token_target: usize,
    reveal_link: bool,
    // Keep credential material out of element IDs and button callbacks.
    pairing_target: usize,
    token_target: usize,
    lan_update: LanUpdate,
    deploy: bool,
    progress: f32,
    deploy_height: std::rc::Rc<std::cell::Cell<Option<f32>>>,
    transition: Option<(Instant, f32)>,
    copied: Option<(CopyKind, Instant)>,
    deploy_copied: Option<(u16, Instant)>,
    menu: Option<HostMenu>,
    removal: Option<HostRemoval>,
    selected: Option<labels::SelectedLabel>,
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    test_selection: Option<String>,
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    test_pairing: std::cell::RefCell<Option<std::rc::Rc<std::cell::RefCell<settings_line::Line>>>>,
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    test_editor_error: std::cell::RefCell<Option<std::rc::Rc<std::cell::RefCell<settings_line::Line>>>>,
}
#[derive(Clone, Copy, PartialEq)]
pub(super) enum CopyKind {
    Link,
    Token,
    Deploy,
}
#[derive(Clone)]
pub(super) enum HostAction {
    Mesh(mesh::Command),
    Edit(Uuid),
    Toggle,
    RevealToken(usize),
    RevealLink(usize),
    Deploy,
    Revert,
    Apply,
    Lan(usize),
    Refresh,
    Copy(CopyKind, usize),
    Remove(Uuid),
    Reconnect(HostTarget),
    Disconnect(HostTarget),
    New(HostTarget),
    RelaySession(relay_machines::RelayTarget),
}
#[derive(Clone, Copy, PartialEq, Eq)]
enum PairingState<'a> {
    Available { url: &'a str, relay: bool },
    NoListener,
    NoAddress,
    Locked,
    WaitingForRelay,
    Loopback,
}

impl<'a> PairingState<'a> {
    fn from_report(c: &'a HostSettings) -> Self {
        let pairing = &c.mobile_pairing;
        if let Some(url) = pairing.url.as_deref().filter(|s| !s.is_empty()) {
            return Self::Available { url, relay: pairing.via == "relay" };
        }
        match pairing.reason.as_deref() {
            Some("no_listener") => Self::NoListener,
            Some("no_lan_address") => Self::NoAddress,
            _ if c.locked("allow_lan") => Self::Locked,
            _ if c.effective.relay_enabled && c.relay.state != "connected" => Self::WaitingForRelay,
            _ => Self::Loopback,
        }
    }

    fn message(self) -> &'static str {
        match self {
            Self::Available { relay: true, .. } => "Reachable through the relay above.",
            Self::Available { relay: false, .. } => "Reachable on this network (LAN access is on).",
            Self::NoListener => "Fugue Server runs without its web port, so no other machine can connect to it.",
            Self::NoAddress => "LAN access is on, but this PC has no network address. Join a network or connect to a relay above.",
            Self::Locked => "LAN access is fixed by the server’s startup options. Connect to a relay above to reach this PC.",
            Self::WaitingForRelay => "Other machines can connect once the relay above is connected. Until then Fugue Server listens on 127.0.0.1 only.",
            Self::Loopback => "Other machines cannot reach this PC. Fugue Server listens on 127.0.0.1 only. Connect to a relay above, or allow LAN access.",
        }
    }
}

fn can_allow_lan(report: &HostSettings) -> bool {
    matches!(PairingState::from_report(report), PairingState::Loopback | PairingState::WaitingForRelay)
        && matches!(report.mobile_pairing.reason.as_deref(), None | Some("loopback_only"))
}

// set_config commits before the server's asynchronous HTTP rebind. The
// response can still describe the previous loopback socket or its error.
#[derive(Default, Clone, Copy, Debug, PartialEq, Eq)]
enum LanUpdate {
    #[default]
    Idle,
    Saving(Instant),
    Checking(Instant),
    Rejected,
    Unconfirmed,
}

impl LanUpdate {
    fn pending(self) -> Option<Instant> {
        match self {
            Self::Saving(at) | Self::Checking(at) => Some(at),
            _ => None,
        }
    }

    fn after_report(self, report: &HostSettings) -> Self {
        if report.locked("allow_lan") || matches!(
            PairingState::from_report(report),
            PairingState::Available { .. } | PairingState::NoAddress
        ) {
            return Self::Idle;
        }
        match self {
            Self::Saving(_) => Self::Checking(Instant::now()),
            Self::Checking(at) if report.listener_failed || at.elapsed() >= Duration::from_secs(10) => {
                Self::Unconfirmed
            }
            _ => self,
        }
    }

    fn notice(self, report: &HostSettings) -> (&'static str, bool) {
        match self {
            Self::Saving(_) | Self::Checking(_) => ("Enabling LAN access…", false),
            Self::Rejected => ("Could not save LAN access. Try again.", true),
            _ if report.listener_failed && !report.locked("allow_lan") => (
                "Fugue Server could not listen on the requested address. Check the web port in Server settings.",
                true,
            ),
            Self::Unconfirmed => ("LAN access was saved, but the listener could not be confirmed. Check Server settings.", true),
            Self::Idle => (PairingState::from_report(report).message(), false),
        }
    }
}

fn relay_notice(message: impl IntoElement, error: bool, theme: crate::theme::ThemeColors) -> gpui::Div {
    let shape = if error {
        r#"<circle cx="8" cy="8" r="7.5"/>"#
    } else {
        r#"<path d="M6.8 1.8 Q8 -0.4 9.2 1.8 L15.7 13 Q16.7 15 14.5 15 H1.5 Q-0.7 15 0.3 13 Z"/>"#
    };
    let hex = if error { "ff3b30" } else { "ff9500" };
    let image = format!(
        r##"<svg xmlns="http://www.w3.org/2000/svg" width="32" height="32" viewBox="0 0 16 16"><g fill="#{hex}">{shape}</g><path stroke="white" stroke-width="1.6" stroke-linecap="round" d="M8 5V9M8 11.8v0.1"/></svg>"##
    );
    div()
        .flex()
        .gap(px(6.))
        .py(px(8.))
        .border_t_1()
        .border_color(theme.fg_alpha(0.16))
        .child(
            div()
                .flex_shrink_0()
                .mt(px(1.))
                .child(svg(image.into_bytes(), 12.)),
        )
        .child(
            div()
                .flex_1()
                .min_w_0()
                .text_size(px(10.5))
                .line_height(px(13.))
                .text_color(if error {
                    rgb(0xff3b30).into()
                } else {
                    theme.secondary
                })
                .child(message),
        )
}

pub(super) use super::super::settings_switch::applying_indicator;

#[test]
fn first_host_read_keeps_deployment_available_and_waits_for_field_overrides() {
    use HostAction::*;
    let mut s = State::default();
    s.start_page_request(true);
    assert!(!s.allows_action(&Action::Focus(Field::RelayAddress)));
    for action in [Toggle, Apply, RevealToken(0), Lan(0), Copy(CopyKind::Link, 0), Copy(CopyKind::Token, 0)] {
        assert!(!s.allows_action(&Action::Host(action)));
    }
    assert!(s.allows_action(&Action::Host(Deploy)));
    let command = Action::Host(Copy(CopyKind::Deploy, 8765));
    assert!(s.allows_action(&command));
    s.finish_page_request(s.generation);
    s.hosts.accept(serde_json::from_value(json!({
        "config":{"relay_url":"https://relay.example:9888"},
        "overridden":["relay_auth_token"]
    })).unwrap(), false);
    assert!(s.allows_action(&Action::Focus(Field::RelayAddress)));
    assert!(s.allows_action(&Action::Host(Toggle)));
    assert!(!s.allows_action(&Action::Host(RevealToken(s.hosts.relay_token_target))));
    assert!(!s.allows_action(&command));
    assert!(s.allows_action(&Action::Host(Copy(CopyKind::Deploy, 9888))));
}

#[test]
fn pairing_uses_relay_progress_and_only_offers_lan_on_editable_loopback() {
    let mut report: HostSettings = serde_json::from_value(json!({
        "config": {"relay_enabled":true},
        "relay": {"state":"connecting"},
        "mobile_pairing": {"reason":"loopback_only", "lan_locked":null}
    })).unwrap();
    assert!(matches!(PairingState::from_report(&report), PairingState::WaitingForRelay));
    assert!(can_allow_lan(&report));
    report.relay.state = "connected".into();
    assert!(matches!(PairingState::from_report(&report), PairingState::Loopback));
    assert!(can_allow_lan(&report));
    report.mobile_pairing.lan_locked = true;
    assert!(matches!(PairingState::from_report(&report), PairingState::Locked));
    assert!(!can_allow_lan(&report));
    report.mobile_pairing.lan_locked = false;
    report.overridden.push("http_bind".into());
    assert!(!can_allow_lan(&report));
    report.overridden.clear();
    for (reason, state) in [
        ("no_listener", PairingState::NoListener),
        ("no_lan_address", PairingState::NoAddress),
    ] {
        report.mobile_pairing.reason = Some(reason.into());
        assert!(PairingState::from_report(&report) == state);
        assert!(!can_allow_lan(&report));
    }
    report.mobile_pairing.url = Some("https://example.invalid/mobile".into());
    report.mobile_pairing.via = "relay".into();
    assert!(matches!(PairingState::from_report(&report), PairingState::Available { relay: true, .. }));
    assert!(!can_allow_lan(&report));
}

#[cfg(test)]
mod lan_tests {
    use super::*;

    fn loopback(error: Option<&str>) -> HostSettings {
        serde_json::from_value(json!({
            "config": {}, "effective": {"auth_token":"fixture-only"},
            "http":{"error":error},
            "mobile_pairing":{"reason":"loopback_only"}
        })).unwrap()
    }

    fn allow(page: &HostPage) -> HostAction {
        HostAction::Lan(page.pairing_target)
    }

    #[test]
    fn write_acknowledgement_waits_for_the_listener_before_offering_another_write() {
        let mut page = HostPage::default();
        page.accept(loopback(None), false);
        let original = allow(&page);
        let copy = HostAction::Copy(CopyKind::Token, page.token_target);
        page.begin_lan_update();
        assert!(!page.current_pairing_action(&original));
        // Even the bind error from a previous attempt can appear in the acknowledgement.
        page.accept(loopback(Some("previous attempt")), false);
        assert!(matches!(page.lan_update, LanUpdate::Checking(_)));
        assert_eq!(page.poll_delay(), Duration::from_secs(1));
        assert!(!page.current_pairing_action(&allow(&page)));
        assert!(page.current_pairing_action(&copy));

        let mut moving = loopback(None);
        moving.mobile_pairing.reason = Some("no_listener".into());
        page.accept(moving, false);
        assert!(page.lan_update.pending().is_some());
        let mut ready = loopback(None);
        ready.mobile_pairing.url = Some("http://192.0.2.9:17777/mobile".into());
        ready.mobile_pairing.via = "lan".into();
        page.accept(ready, false);
        assert_eq!(page.lan_update, LanUpdate::Idle);
        assert_eq!(page.poll_delay(), Duration::from_secs(30));
        assert!(page.current_pairing_action(&HostAction::RevealLink(page.pairing_target)));
        assert!(!page.current_pairing_action(&original));
    }

    #[cfg(windows)]
    #[test]
    fn relay_tab_retires_preedit_even_when_returning_to_the_same_field() {
        let mut s = State::default();
        s.accept_hosts(loopback(None), false);
        s.next_field(false);
        let (line, value, _) = s.active_line().unwrap();
        line.mark(value, None, "ni", Some(2..2));
        let original = line.composition_id().unwrap();
        s.next_field(false);
        let (line, _, secret) = s.active_line().unwrap();
        assert!(secret && line.composition_id().is_none());
        s.next_field(true);
        let (line, value, _) = s.active_line().unwrap();
        assert!(line.composition_id().is_none());
        line.mark(value, None, "ni", Some(2..2));
        assert_ne!(line.composition_id().unwrap(), original);
        assert!(!s.hosts.dirty());
    }

    #[test]
    fn lan_write_keeps_relay_keyboard_input_live_without_allowing_overlapping_writes() {
        let mut s = State::default();
        s.accept_hosts(loopback(None), false);
        s.start_page_request(false);
        s.hosts.begin_lan_update();
        s.next_field(true);
        assert_eq!(s.focus, Some(Field::RelayName));
        assert!(s.allows_action(&Action::Focus(Field::RelayName)));
        assert!(s.commit_line(None, "Office"));
        assert!(!s.allows_action(&Action::Host(HostAction::Apply)));
        s.finish_page_request(s.generation);
        s.accept_hosts(loopback(None), false);
        assert!(s.hosts.checking_listener());
        assert_eq!(s.focus, Some(Field::RelayName));
        assert_eq!(s.hosts.draft.node_name, "Office");
        assert!(s.allows_action(&Action::Host(HostAction::Apply)));
        assert!(!s.allows_action(&Action::Host(allow(&s.hosts))));
    }

    #[test]
    fn rejection_and_bind_failure_preserve_drafts_and_allow_a_fresh_retry() {
        let mut page = HostPage::default();
        page.accept(loopback(None), false);
        page.draft.node_name = "Draft".into();
        let original = allow(&page);
        page.begin_lan_update();
        page.lan_rejected();
        page.accept(loopback(None), false);
        assert_eq!(page.lan_update, LanUpdate::Rejected);
        assert!(!page.current_pairing_action(&original));
        let retry = allow(&page);
        assert!(page.current_pairing_action(&retry));
        page.begin_lan_update();
        page.accept(loopback(None), false);
        page.accept(loopback(Some("cannot listen")), false);
        assert_eq!(page.lan_update, LanUpdate::Unconfirmed);
        assert!(page.lan_update.notice(page.report.as_ref().unwrap()).1);
        assert!(!page.current_pairing_action(&retry));
        assert!(page.current_pairing_action(&allow(&page)));
        assert_eq!(page.draft.node_name, "Draft");
        assert!(page.dirty() && page.issue.is_none());
    }

    #[test]
    fn late_reads_stop_fast_polling_and_disconnect_drops_the_pending_change() {
        for read_error in [false, true] {
            let mut page = HostPage::default();
            page.accept(loopback(None), false);
            page.lan_update = LanUpdate::Checking(Instant::now() - Duration::from_secs(11));
            if read_error {
                page.read_failed("timeout".into());
            } else {
                page.accept(loopback(None), false);
            }
            assert_eq!(page.lan_update, LanUpdate::Unconfirmed);
            assert_eq!(page.poll_delay(), Duration::from_secs(30));
            assert!(page.current_pairing_action(&allow(&page)));
            page.begin_lan_update();
            page.disconnected();
            assert_eq!(page.lan_update, LanUpdate::Idle);
            page.accept(loopback(None), false);
            assert!(page.current_pairing_action(&allow(&page)));
        }
    }
}

#[test]
fn held_pairing_buttons_track_the_original_value_across_refresh_and_disconnect() {
    let report = |token: &str, url: Option<&str>| serde_json::from_value::<HostSettings>(json!({
        "config": {}, "effective": {"auth_token":token},
        "mobile_pairing":{"url":url, "reason":"loopback_only"}
    })).unwrap();
    let link = Some("https://example.invalid/mobile");
    let mut page = HostPage::default();
    page.accept(report("one", None), false);
    let allow = HostAction::Lan(page.pairing_target);
    let token = HostAction::Copy(CopyKind::Token, page.token_target);
    assert!(page.current_pairing_action(&allow));
    page.accept(report("one", link), false);
    assert!(!page.current_pairing_action(&allow));
    assert!(page.current_pairing_action(&token));
    let reveal = HostAction::RevealLink(page.pairing_target);
    let copy = HostAction::Copy(CopyKind::Link, page.pairing_target);
    page.accept(report("one", link), false);
    assert!(page.current_pairing_action(&copy) && page.current_pairing_action(&reveal));
    page.accept(report("one", None), false);
    assert!(!page.current_pairing_action(&allow));
    page.accept(report("one", link), false);
    assert!(!page.current_pairing_action(&copy) && !page.current_pairing_action(&reveal));
    let copy = HostAction::Copy(CopyKind::Link, page.pairing_target);
    page.accept(report("two", link), false);
    assert!(!page.current_pairing_action(&copy) && !page.current_pairing_action(&token));
    let token = HostAction::Copy(CopyKind::Token, page.token_target);
    page.disconnected();
    page.accept(report("two", link), false);
    assert!(!page.current_pairing_action(&token));
}

#[test]
fn reconnect_only_keeps_edited_relay_credentials() {
    let report = |token: &str| serde_json::from_value::<HostSettings>(json!({
        "config":{"relay_auth_token":token, "node_name":"old"},
        "effective":{"auth_token":"fixture-only"},
        "mobile_pairing":{"url":"https://example.invalid/pair"}
    })).unwrap();
    for edit in [None, Some(""), Some("draft")] {
        let mut page = HostPage::default();
        page.accept(report("initial"), false);
        page.draft.node_name = "user edit".into();
        if let Some(value) = edit {
            page.draft.relay_auth_token = value.into();
        }
        page.reveal_token = true;
        page.reveal_link = true;
        page.copied = Some((CopyKind::Link, Instant::now()));
        page.disconnected();
        page.disconnected();
        let old = page.report.as_ref().unwrap();
        assert!(old.mobile_pairing.url.is_none());
        assert!(old.effective.auth_token.is_empty() && old.config.relay_auth_token.is_empty());
        assert!(!page.reveal_link && !page.reveal_token && page.copied.is_none());
        assert_eq!(page.draft.relay_auth_token, edit.unwrap_or_default());
        page.accept(report("replacement"), false);
        assert_eq!(page.draft.relay_auth_token, edit.unwrap_or("replacement"));
        assert_eq!(page.draft.node_name, "user edit");
    }
}

impl HostPage {
    fn index(key: Field) -> Option<usize> {
        match key {
            Field::RelayAddress => Some(0),
            Field::RelayToken => Some(1),
            Field::RelayName => Some(2),
            _ => None,
        }
    }
    pub(super) fn blur_fields(&mut self) {
        self.selected = None;
        for line in &mut self.fields {
            line.blur();
        }
    }
    pub(super) fn relay_line(
        &mut self,
        key: Field,
    ) -> Option<(&mut settings_line::Line, &mut String, bool)> {
        let i = Self::index(key)?;
        let field = ["relay_url", "relay_auth_token", "node_name"][i];
        if self.report.as_ref().is_none_or(|c| c.locked(field)) {
            return None;
        }
        let value = match key {
            Field::RelayAddress => &mut self.draft.relay_url,
            Field::RelayName => &mut self.draft.node_name,
            _ => &mut self.draft.relay_auth_token,
        };
        Some((&mut self.fields[i], value, key == Field::RelayToken))
    }

    pub(super) fn clear_error(&mut self) {
        self.validation = None;
        if matches!(self.issue, Some(relay_form::Issue::Save(_))) {
            self.issue = None;
        }
    }
    pub(super) fn dirty(&self) -> bool {
        self.token_edited_offline || self.report.as_ref().is_some_and(|c| self.changed_from(&c.config))
    }
    pub(super) fn accept(&mut self, mut report: HostSettings, applied: bool) {
        self.merge_directory(&mut report);
        let next_lan = self.lan_update.after_report(&report);
        let prior = self.report.as_ref();
        let new_token = prior.is_none_or(|old| old.effective.auth_token != report.effective.auth_token);
        if new_token {
            self.token_target = local::next_target();
        }
        if new_token || next_lan != self.lan_update || prior.is_none_or(|old| {
            PairingState::from_report(old) != PairingState::from_report(&report)
                || can_allow_lan(old) != can_allow_lan(&report)
        }) {
            self.pairing_target = local::next_target();
        }
        if let Some(old) = &self.report {
            // A periodic read can rotate a token or replace a LAN link with
            // a relay link while the previous one is revealed or selected.
            let new_link = new_token || old.mobile_pairing.url != report.mobile_pairing.url;
            if new_link {
                self.reveal_link = false;
                self.clear_pairing_selection();
            }
            if self.copied.is_some_and(|(kind, _)| match kind {
                CopyKind::Link => new_link,
                CopyKind::Token => new_token,
                CopyKind::Deploy => false,
            }) {
                self.copied = None;
            }
        }
        self.lan_update = next_lan;
        self.merge_form(&report, applied);
        self.loaded = Some(Instant::now());
        self.report = Some(report)
    }
    pub(super) fn writing_config(&self) -> bool {
        self.applying.is_some() || matches!(self.lan_update, LanUpdate::Saving(_))
    }

    pub(super) fn checking_listener(&self) -> bool {
        matches!(self.lan_update, LanUpdate::Checking(_))
    }

    pub(super) fn begin_lan_update(&mut self) {
        self.pairing_target = local::next_target();
        self.lan_update = LanUpdate::Saving(Instant::now());
    }

    pub(super) fn lan_rejected(&mut self) {
        self.pairing_target = local::next_target();
        self.lan_update = LanUpdate::Rejected;
    }

    fn poll_delay(&self) -> Duration {
        let fast = self.report.as_ref().is_some_and(|v| {
            v.effective.relay_enabled && v.relay.state != "connected"
                || v.mobile_pairing.reason.as_deref() == Some("no_listener")
        });
        Duration::from_secs(if self.lan_update.pending().is_some() { 1 } else if fast { 3 } else { 30 })
    }

    pub(super) fn disconnected(&mut self) {
        self.mesh_error = None;
        self.lan_update = LanUpdate::Idle;
        self.pairing_target = local::next_target();
        self.token_target = local::next_target();
        self.relay_token_target = local::next_target();
        self.discovery = None;
        self.applying = None;
        self.submitted = None;
        self.issue = None;
        self.deferred = None;
        self.hide_secrets();
        self.copied = None;
        self.deploy_copied = None;
        self.selected = None;
        self.fields = Default::default();
        self.loaded = None;
        // Keep the saved relay fields only as the baseline for merging
        // unfinished edits. Pairing and effective values belong to the old pipe.
        if let Some(report) = &mut self.report {
            self.token_edited_offline |= self.draft.relay_auth_token != report.config.relay_auth_token;
            if !self.token_edited_offline {
                self.draft.relay_auth_token.clear();
            }
            report.config.relay_auth_token.clear();
            report.mobile_pairing = Default::default();
            report.effective = Default::default();
            report.relay = Default::default();
            report.machines.clear();
            report.discovery_error = None;
        }
    }

    pub(super) fn can_reveal_relay_token(&self, target: usize) -> bool {
        target == self.relay_token_target && self.editable(Field::RelayToken)
    }

    pub(super) fn hide_secrets(&mut self) {
        self.menu = None;
        self.reveal_link = false;
        self.reveal_token = false
    }
    pub(super) fn animate(&mut self, window: &Window, motion: Motion) {
        self.animate_removal(window, motion);
        let goal = if self.deploy { 1. } else { 0. };
        if let Some((at, start)) = self.transition {
            let seconds = if motion == Motion::Natural {
                0.25
            } else {
                0.18
            };
            let t = at.elapsed().as_secs_f32() / (seconds * (goal - start).abs().max(0.2));
            if t < 1. && motion != Motion::Off && !crate::config::reduce_motion() {
                self.progress = start + (goal - start) * t * t * (3. - 2. * t);
                window.request_animation_frame();
                return;
            }
            self.transition = None;
        }
        self.progress = goal;
    }
    fn deploy_port(&self) -> u16 {
        Address::parse(&self.draft.relay_url).map_or(8765, |a| a.port)
    }
    fn command(&self) -> String {
        let port = self.deploy_port();
        let repo = std::env::var("FUGUE_RELAY_GIT_URL")
            .ok()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| "<fugue-repo-url>".into());
        format!(
            "git archive --remote={} main relay/deploy.sh | tar -xO | bash -s -- --port {port}",
            repo.trim()
        )
    }
    pub(super) fn current_pairing_action(&self, action: &HostAction) -> bool {
        if let HostAction::Copy(CopyKind::Deploy, port) = action {
            return *port == usize::from(self.deploy_port());
        }
        let Some(c) = &self.report else { return false };
        match action {
            HostAction::Lan(id) => *id == self.pairing_target
                && self.lan_update.pending().is_none() && can_allow_lan(c),
            HostAction::RevealLink(id) | HostAction::Copy(CopyKind::Link, id) => {
                *id == self.pairing_target
                    && matches!(PairingState::from_report(c), PairingState::Available { .. })
            }
            HostAction::Copy(CopyKind::Token, id) => {
                *id == self.token_target && !c.effective.auth_token.is_empty()
            }
            _ => false,
        }
    }
    fn record_copy(&mut self, kind: CopyKind) {
        if kind == CopyKind::Deploy {
            self.deploy_copied = Some((self.deploy_port(), Instant::now()));
        } else {
            self.copied = Some((kind, Instant::now()));
        }
    }
    fn copied(&self, kind: CopyKind) -> bool {
        if kind == CopyKind::Deploy {
            return self.deploy_copied.is_some_and(|(port, at)| {
                at.elapsed() < Duration::from_secs(2) && port == self.deploy_port()
            });
        }
        self.copied
            .is_some_and(|(k, t)| kind == k && t.elapsed() < Duration::from_secs(2))
    }
}
impl FugueWorkspace {
    pub(super) fn poll_host_status(&mut self, cx: &mut Context<Self>) {
        let generation = self.services.generation;
        let request = self.services.hosts.request;
        let delay = self.services.hosts.poll_delay();
        cx.spawn(async move |view, cx| {
            cx.background_executor().timer(delay).await;
            let _ = view.update(cx, |this, cx| {
                let s = &this.services;
                if s.generation != generation
                    || s.hosts.request != request
                    || s.error.is_some()
                    || s.loading
                    || this.settings_page != SettingsTab::RemoteHosts
                {
                    return;
                }
                if s.editor.is_some() {
                    this.poll_host_status(cx)
                } else {
                    this.server_request("server.get_config", json!({}), cx)
                }
            });
        })
        .detach();
    }
    pub(super) fn host_key(&mut self, key: &gpui::Keystroke, cx: &mut Context<Self>) -> bool {
        if self.host_removal_key(key, cx) || self.host_menu_key(key, cx) {
            return true;
        }
        let s = &mut self.services;
        if key.key == "enter" && s.focus.is_some() {
            self.service_action(Action::Host(HostAction::Apply), cx);
            return true;
        }
        if key.key == "tab" && s.focus.is_none() && s.hosts.report.is_some() {
            self.search.blur();
            s.next_field(key.modifiers.shift);
            cx.notify();
            return true;
        }
        false
    }
    pub(super) fn host_action(&mut self, action: HostAction, cx: &mut Context<Self>) {
        use HostAction::*;
        if self.services.has_sheet() || self.services.hosts.menu_open() {
            return;
        }
        if self.search.server_only
            && matches!(&action, New(_) | RelaySession(_) | Reconnect(_) | Disconnect(_))
        {
            return;
        }
        let page = &mut self.services.hosts;
        match action {
            Mesh(command) => self.mesh_action(command, cx),
            Edit(id) => self.edit_host(Some(id), String::new(), String::new(), cx),
            Toggle => {
                if page.report.as_ref().is_none_or(|c| c.locked("relay_url")) {
                    return;
                }
                page.draft.relay_enabled = !page.draft.relay_enabled;
                page.clear_error();
            }
            RevealToken(target) => {
                // Blurring the field can settle an IME cancellation and install
                // a newer value after the initial action check.
                if page.can_reveal_relay_token(target) {
                    page.reveal_token = !page.reveal_token;
                }
            }
            RevealLink(_) => {
                page.clear_pairing_selection();
                page.reveal_link = !page.reveal_link;
            }
            Deploy => {
                page.deploy = !page.deploy;
                page.transition = Some((Instant::now(), page.progress))
            }
            Revert => {
                page.revert();
                self.services.error = None;
            }
            Apply => {
                if !page.dirty() {
                    return;
                }
                let Some(report) = &page.report else { return };
                match report.patch(&page.draft) {
                    Err(msg) => page.validation = Some(msg),
                    Ok(patch) => {
                        page.validation = None;
                        self.server_request("server.set_config", patch, cx)
                    }
                }
            }
            Lan(_) => self.server_request("server.set_config", json!({"allow_lan":true}), cx),
            Refresh => self.refresh_relay_machines(cx),
            Copy(kind, _) => {
                let text = match (kind, &page.report) {
                    (CopyKind::Link, Some(c)) => c.mobile_pairing.url.clone().unwrap_or_default(),
                    (CopyKind::Token, Some(c)) => c.effective.auth_token.clone(),
                    (CopyKind::Deploy, _) => page.command(),
                    _ => return,
                };
                if text.is_empty() {
                    return;
                }
                cx.write_to_clipboard(ClipboardItem::new_string(text));
                page.record_copy(kind);
                cx.spawn(async move |view, cx| {
                    cx.background_executor().timer(Duration::from_secs(2)).await;
                    let _ = view.update(cx, |_, cx| cx.notify());
                })
                .detach();
            }
            Remove(id) if self.search.server_only => {
                if let Some(host) = self.remote_hosts.iter().find(|h| h.record.id == id) {
                    page.removal = Some(HostRemoval::new(&host.record));
                    self.search.blur();
                }
            }
            Remove(id) => self.remove_remote_host(id),
            Reconnect(target) => {
                if let Some(host) = target.resolve(&self.remote_hosts, false) {
                    self.spawn_remote_connect(host.record.clone(), false)
                }
            }
            Disconnect(target) => {
                if target.resolve(&self.remote_hosts, true).is_some() {
                    self.disconnect_remote_host(target.id)
                }
            }
            // TerminalServerSettingsHosting uses createSession on the configured
            // row and createSessionOrReconnect only on an added relay machine.
            New(target) => {
                let Some(client) = target.resolve(&self.remote_hosts, true)
                    .and_then(|host| host.client.as_ref()).filter(|c| c.is_connected()).cloned()
                else { return };
                self.queue_session(client, None, None, false, self.settings_source());
            }
            RelaySession(target) => {
                if target.current(page, &self.remote_hosts) {
                    if let Some(saved) = target.saved {
                        self.request_remote_session(saved.id, self.settings_source());
                    }
                }
            }
        }
    }
    fn host_button(
        &self,
        id: impl Into<gpui::ElementId>,
        label: &'static str,
        action: HostAction,
        primary: bool,
        cx: &mut Context<Self>,
    ) -> gpui::Stateful<gpui::Div> {
        self.button(id, label, Action::Host(action), primary, cx)
            .h(px(20.))
            .rounded(px(5.))
            .px(px(9.))
            .text_size(px(11.))
            .flex_shrink_0()
    }
    fn host_rule(&self) -> gpui::Div {
        div()
            .flex()
            .items_center()
            .gap(px(8.))
            .w_full()
            .min_h(px(41.))
            .border_t_1()
            .border_color(self.theme().fg_alpha(0.16))
    }
    fn host_heading(&self, label: &'static str) -> gpui::Div {
        div()
            .pt(px(30.))
            .child(self.heading(label, None).relative().bottom(px(1.)))
    }
    fn host_eye(
        &self,
        id: impl Into<SharedString>,
        visible: bool,
        action: HostAction,
        enabled: bool,
        cx: &mut Context<Self>,
    ) -> gpui::Stateful<gpui::Div> {
        let t = self.theme();
        let tip = self.tr(if visible { "Hide Token" } else { "Show Token" });
        self.service_eye(id, visible, Action::Host(action), enabled, cx)
            .when(enabled, |d| {
                d.tooltip(move |_, cx| update_notice::detail(tip, t, cx))
            })
    }
    pub(super) fn service_eye(
        &self,
        id: impl Into<SharedString>,
        visible: bool,
        action: Action,
        enabled: bool,
        cx: &mut Context<Self>,
    ) -> gpui::Stateful<gpui::Div> {
        let t = self.theme();
        let id = id.into();
        let button = if enabled {
            self.switches.pressed
                .card(id, 0.6, cx.listener(move |this, _: &MouseUpEvent, _, cx| {
                    this.service_action(action.clone(), cx)
                }))
                .hover(move |s| s.bg(t.hover_fill()))
        } else {
            div().id(id).opacity(0.45)
        };
        button
            .size(px(20.))
            .flex_shrink_0()
            .rounded(px(4.))
            .child(
                gpui::canvas(
                    |_, _, _| (),
                    move |bounds, _, window, _| {
                        let p = |x, y| bounds.origin + gpui::point(px(x), px(y));
                        let mut path = gpui::PathBuilder::stroke(px(1.35));
                        for k in [-1., 1.] {
                            path.move_to(p(1.7, 9.5));
                            path.curve_to(p(18.3, 9.5), p(10., 9.5 + k * 10.));
                            path.move_to(p(7.6, 9.5));
                            path.curve_to(p(12.4, 9.5), p(10., 9.5 + k * 4.8));
                        }
                        if visible {
                            path.move_to(p(3., 3.));
                            path.line_to(p(17., 17.))
                        }
                        if let Ok(path) = path.build() {
                            window.paint_path(path, t.foreground);
                        }
                    },
                )
                .size_full(),
            )
    }
    fn relay_input(&self, key: Field, cx: &mut Context<Self>) -> gpui::Div {
        let s = &self.services;
        let h = &s.hosts;
        let d = &h.draft;
        let t = self.theme();
        let (label, val, hint) = match key {
            Field::RelayAddress => (
                "Relay address",
                &d.relay_url,
                "relay.example.com:8765",
            ),
            Field::RelayToken => (
                "Relay access token",
                &d.relay_auth_token,
                "Printed by the relay's deploy script",
            ),
            _ => (
                "This PC’s name on the relay",
                &d.node_name,
                "Computer name",
            ),
        };
        let secret = key == Field::RelayToken;
        let focused = s.focus == Some(key);
        let enabled = s.allows_action(&Action::Focus(key));
        let hint = if key == Field::RelayName {
            h.report.as_ref().map(|c| &c.effective.node_name)
                .filter(|name| !name.is_empty()).cloned()
                .unwrap_or_else(|| std::env::var("COMPUTERNAME").unwrap_or_default())
        } else {
            self.tr(hint).to_owned()
        };
        let line = &h.fields[HostPage::index(key).unwrap()];
        self.host_rule()
            .child(
                div()
                    .relative()
                    .bottom(px(2.))
                    .flex_1()
                    .min_w_0()
                    .truncate()
                    .child(self.tr(label)),
            )
            .child(
                div()
                    .relative()
                    .bottom(px(if secret { 3. } else { 2. }))
                    .w(px((self.settings_split.content() - 224.).clamp(168., 261.)))
                    .flex_shrink_0()
                    .flex()
                    .items_center()
                    .gap(px(4.))
                    .child(
                        div()
                            .id(("host-input", key as usize))
                            .h(px(25.))
                            .flex_1()
                            .min_w_0()
                            .pl(px(6.))
                            .pr(px(if secret { 3. } else { 2. }))
                            .rounded(px(6.))
                            .bg(if t.dark {
                                t.surface
                            } else {
                                rgb(0xffffff).into()
                            })
                            .border_1()
                            .border_color(if focused {
                                self.settings_tint(&t)
                            } else {
                                t.fg_alpha(0.15)
                            })
                            .flex()
                            .items_center()
                            .overflow_hidden()
                            .when(key != Field::RelayName, |v| v.font_family("Consolas"))
                            .when(!enabled, |v| v.opacity(0.55))
                            .when(enabled, |v| {
                                v.cursor_text().on_mouse_down(
                                    MouseButton::Left,
                                    cx.listener(move |this, e: &MouseDownEvent, _, cx| {
                                        this.service_field_down(key, e, cx);
                                    }),
                                )
                            })
                            .child(line.field(
                                val,
                                &hint,
                                focused && enabled,
                                secret && !h.reveal_token,
                                !secret || !val.is_empty(),
                                if key == Field::RelayName { 13. } else { 13.55 },
                                t,
                            )),
                    )
                    .when(secret, |v| {
                        v.child(self.host_eye(
                            format!("show-relay-token-{}", h.relay_token_target),
                            h.reveal_token,
                            HostAction::RevealToken(h.relay_token_target),
                            enabled,
                            cx,
                        ))
                    }),
            )
    }

    fn locked_fields(&self, c: &HostSettings) -> Option<String> {
        let names = [
            ("relay_url", "relay address"),
            ("relay_auth_token", "relay access token"),
            ("node_name", "name"),
        ]
        .into_iter()
        .filter(|(key, _)| c.locked(key))
        .map(|(_, label)| self.tr(label))
        .collect::<Vec<_>>();
        (!names.is_empty()).then(||self.tr("Fugue Server was started with the %@ on its command line or in its environment (--relay, --relay-auth-token, --node-name). It cannot be changed here while that run lasts.").replace("%@",&names.join(", ")))
    }

    fn relay_section(&self, cx: &mut Context<Self>) -> gpui::Div {
        use HostAction::*;
        let h = &self.services.hosts;
        let t = self.theme();
        let editable = self.services.allows_action(&Action::Host(Toggle));
        let plain =
            h.draft.relay_enabled && Address::parse(&h.draft.relay_url).is_ok_and(|a| a.clear);
        let (status, color) = match &h.report {
            Some(c) => (self.relay_status_text(c), c.status().1),
            None => (self.tr("Reading Fugue Server's settings…").to_owned(), 0),
        };
        let ink = if color == 0xe74840 {
            rgb(color).into()
        } else if color == 0 && !t.dark && !self.prefs.language.is_chinese() {
            t.fg_alpha(0.61)
        } else {
            t.secondary
        };

        self.panel()
          .child(div().min_h(px(66.)).pt(px(9.)).pb(px(8.)).flex().gap(px(10.))
              .child(div().flex_1().min_w_0().child(self.tr("Connect to a relay"))
                .child(self.detail(self.tr("This PC's Fugue Server registers with one relay. Other machines on it can then find and reach this PC from anywhere, with its token.")).text_color(self.server_footnote_ink()).mt(px(1.))))
              .child(div().pt(px(1.)).child(self.settings_switch("host-relay",h.draft.relay_enabled,editable,
                  cx.listener(|this,_,_,cx|this.service_action(Action::Host(Toggle),cx))).h(px(17.)))))
          .children([Field::RelayAddress,Field::RelayToken,Field::RelayName].into_iter().map(|f|self.relay_input(f,cx)))
          .when_some(h.report.as_ref().and_then(|c| self.locked_fields(c)),|d,note|d.child(self.host_rule().gap(px(6.)).py(px(9.))
              .child(relay_machines::lock(t.secondary)).child(self.detail(note).flex_1().min_w_0())))
          .when(plain,|d|d.child(relay_notice(self.tr("This address is not encrypted (http). Anyone on the network path can read access links, session tokens and everything typed in the web terminal. Use an https:// address to encrypt the connection."),false,t)))
          .when_some(self.relay_problem(),|d,msg|d.child(relay_notice(
              self.host_label(HostLabel::Validation,msg,rgb(0xff3b30).into(),cx),true,t)))
          .child(self.host_rule()
             // RelayStatusLine uses a 45% secondary system label for the idle dot.
             .child(div().size(px(7.)).rounded_full().bg(if color == 0 {
                 gpui::hsla(0., 0., if t.dark { 1. } else { 0. }, 0.5 * 0.45)
             } else { rgb(color).into() }))
             .child(self.host_label(HostLabel::Relay,status,ink,cx))
             .when_some(h.applying, |d,start|d.child(applying_indicator(start,t.secondary,self.prefs.motion!=Motion::Off && !crate::config::reduce_motion())))
             .when(h.dirty(),|d|d.child(self.host_button("relay-revert","Revert",Revert,false,cx)))
             .child(self.host_button("relay-apply","Apply",Apply,true,cx)
                 .min_w(px(50.)).font_weight(FontWeight::MEDIUM)))
          .child(self.deploy_help(cx))
    }
    fn pairing(&self, c: &HostSettings, cx: &mut Context<Self>) -> gpui::Div {
        use HostAction::*;
        let h = &self.services.hosts;
        let copy_token = |cx: &mut Context<Self>| {
            self.host_button(
                ("copy-server-token", h.token_target),
                if h.copied(CopyKind::Token) { "Copied" } else { "Copy Token" },
                Copy(CopyKind::Token, h.token_target),
                false,
                cx,
            )
        };
        let token = !c.effective.auth_token.is_empty();
        let target = h.pairing_target;
        let state = PairingState::from_report(c);
        let panel = self.panel().py(px(13.));
        let theme = self.theme();
        let PairingState::Available { url, .. } = state else {
            let (message, failed) = h.lan_update.notice(c);
            let ink = if failed { rgb(0xff3b30).into() } else { theme.secondary };
            let icon = if let Some(at) = h.lan_update.pending() {
                div().child(applying_indicator(
                    at, ink, self.prefs.motion != Motion::Off && !crate::config::reduce_motion(),
                ))
            } else {
                let path = if failed {
                    "M10 2A8 8 0 1 1 9.99 2 M10 6V10.5 M10 14V14.2"
                } else {
                    "M2 2L18 18 M4 5A8 8 0 0 0 15 16 M6 3A8 8 0 0 1 17 14 M2 10H9 M12 10H18 M7 8Q6 15 10 18 M10 2Q13 4 13 10"
                };
                div().mt(px(1.)).child(symbol(path, ink, 14.))
            };
            let notice = div()
                .flex()
                .items_start()
                .gap(px(6.))
                .child(icon.flex_shrink_0())
                .child(self.detail(self.tr(message)).text_color(ink).min_w_0().flex_1());
            return panel.child(notice).when(token || can_allow_lan(c), |d| {
                d.child(
                    div()
                        .mt(px(8.))
                        .flex()
                        .gap(px(8.))
                        .when(can_allow_lan(c), |d| {
                            let tip = self.tr("Fugue Server listens on every network interface, so phones and other machines on this network can connect. Its token still guards it.");
                            d.child(
                                self.host_button(("allow-lan", target), "Allow LAN Access", Lan(target), false, cx)
                                    .tooltip(move |_, cx| update_notice::detail(tip, theme, cx)),
                            )
                        })
                        .when(token, |d| d.child(copy_token(cx))),
                )
            });
        };
        let display = if h.reveal_link { url.to_owned() } else { masked_link(url) };
        panel.flex().items_start().gap(px(14.))
            .child(link_qr::Tile::Pairing.render(url, theme.fg_alpha(0.14)))
            .child(
                div().flex_1().min_w_0().flex().flex_col().gap(px(8.))
                    .child(self.detail(self.tr("On another machine, open Settings › Remote Hosts › Add Remote Host and import this QR code or paste the link. It contains this PC’s token. Share it only with machines you trust.")))
                    .child(
                        div().flex().gap(px(4.)).items_center()
                            .child(self.host_label(HostLabel::Pairing, display, theme.foreground, cx))
                            .child(self.host_eye(
                                format!("show-server-link-{target}"), h.reveal_link,
                                RevealLink(target), !self.services.unavailable(), cx,
                            )),
                    )
                    .child(
                        div().flex().gap(px(8.))
                            .child(self.host_button(
                                ("copy-server-link", target),
                                if h.copied(CopyKind::Link) { "Copied" } else { "Copy Link" },
                                Copy(CopyKind::Link, target), false, cx,
                            ))
                            .when(token, |d| d.child(copy_token(cx))),
                    )
                    .child(self.detail(self.tr(state.message()))),
            )
    }
    fn supports_host_list(&self) -> bool {
        // Both settings windows use the same server capability. Only an
        // offline workspace without a server can use the local fallback.
        self.local_server_info.as_ref()
            .map_or(self.local_server.is_none(), |info| info.remote_registry)
    }

    fn host_add_button(
        &self,
        machine: Option<relay_machines::RelayTarget>,
        cx: &mut Context<Self>,
    ) -> gpui::Stateful<gpui::Div> {
        let t = self.theme();
        let add = machine.is_none();
        let enabled = self.supports_host_list();
        let key = machine.as_ref().map_or_else(|| SharedString::from("host-add"), |m| m.key());
        let button = if enabled && !self.services.has_sheet() && !self.services.hosts.menu_open() {
            self.switches.pressed.card(key, 0.68, cx.listener(move |this, _, _, cx| {
                if !this.supports_host_list() || this.services.has_sheet() || this.services.hosts.menu_open() {
                    return;
                }
                if let Some(target) = &machine {
                    if target.saved.is_none() && target.current(&this.services.hosts, &this.remote_hosts) {
                        this.edit_host(None, target.name.clone(), target.address.clone(), cx);
                    }
                } else {
                    this.edit_host(None, String::new(), String::new(), cx);
                }
            }))
        } else {
            div().id(key)
        };
        button
            .flex_shrink_0()
            .h(px(if add { 24. } else { 21. }))
            .px(px(12.))
            .rounded(px(6.))
            .flex()
            .items_center()
            .justify_center()
            .when(add, |s| s.min_w(px(140.)).font_weight(FontWeight::MEDIUM))
            .when(add && !self.prefs.language.is_chinese(), |s| {
                s.w(px(140.)).px(px(9.)).whitespace_nowrap().relative().bottom(px(0.5))
            })
            .bg(self.settings_tint(&t))
            .when(!enabled, |d| d.opacity(0.4))
            .text_size(px(if add { 12.75 } else { 11.5 }))
            .text_color(t.accent_on_solid)
            .child(self.tr(if add {
                "Add Remote Host…"
            } else {
                "Connect…"
            }))
            .when(enabled, |d| d.hover(|d| d.opacity(0.86)))
    }
    pub(super) fn host_page(&self, cx: &mut Context<Self>) -> gpui::Div {
        let h = &self.services.hosts;
        let mut root=div().when(!self.prefs.language.is_chinese(),|d|d.font_family("Segoe UI Variable Small").text_size(px(13.5)))
            .child(self.panel().min_h(px(69.)).flex().items_center().gap(px(26.))
                .child(div().flex_1().min_w_0()
                  .child(self.settings_group_title("Remote Hosts").relative().bottom(px(1.))
                      .text_size(px(13.5)))
                  .child(self.detail(self.tr("Add a Fugue HTTP, HTTPS, Relay, or SSH address to use its sessions in every window."))
                    .mt(px(2.)).text_color(self.server_footnote_ink()).text_size(px(10.75)).line_height(px(13.))
                    .when(!self.prefs.language.is_chinese(), |d| d.relative().bottom(px(1.)))))
                .child(self.host_add_button(None,cx)))
            .child(self.host_heading("Configured Hosts"))
            .child(self.configured(cx).when(self.registry.borrow().sync_failed, |panel| {
                let message = self.tr("Could not sync remote hosts with Fugue Server.");
                panel.child(relay_notice(self.host_label(HostLabel::RegistryError, message.into(), rgb(0xff3b30).into(), cx), true, self.theme()))
            }))
            .child(self.host_heading("Discovered Servers"))
            .child(self.mesh_section(cx))
            .child(self.host_heading("Relay Server"));
        if let Some(msg) = &self.services.error {
            root = root.child(self.server_error(msg.clone(), cx))
        }
        if h.report.is_none() && self.services.error.is_some() && !self.services.loading {
            return root;
        }
        root.child(self.relay_section(cx))
            .child(self.host_heading("Machines on the Relay"))
            .child(self.machines(cx))
            .child(self.host_heading("Connect to This PC"))
            .child(match &h.report {
                Some(c) => self.pairing(c, cx),
                None => self.panel().py(px(12.))
                    .child(self.detail(self.tr("Reading Fugue Server's settings…"))),
            })
    }
}

#[cfg(all(windows, feature = "visual-tests"))]
impl FugueWorkspace {
    pub(in crate::workspace_view) fn fixture_relay_controls(&mut self, state: &str) {
        let s = &mut self.services;
        s.blur();
        s.loading = false;
        s.hosts.applying = None;
        s.hosts.submitted = None;
        s.hosts.issue = None;
        let h = &mut s.hosts;
        h.validation = None;
        let report = h.report.as_mut().unwrap();
        report.overridden.clear();
        report.relay = Default::default();
        report.effective.relay_enabled = false;
        report.effective.relay_url.clear();
        h.draft = report.config.clone();
        match state {
            "partial" => report.overridden = vec!["node_name".into()],
            "locked" => {
                report.overridden = vec![
                    "node_name".into(),
                    "relay_url".into(),
                    "relay_auth_token".into(),
                ]
            }
            "busy" | "cleartext" => {
                h.draft.relay_enabled = true;
                h.draft.relay_url = if state == "busy" {
                    "https://relay.example"
                } else {
                    "http://relay.example:8765"
                }
                .into();
                if state == "busy" {
                    s.loading = true;
                    h.begin_apply();
                }
            }
            "failed" | "reconnecting" => {
                report.effective.relay_enabled = true;
                report.effective.relay_url = "https://relay.example".into();
                report.config.relay_enabled = true;
                report.config.relay_url = report.effective.relay_url.clone();
                h.draft = report.config.clone();
                report.relay.state = state.into();
                if state == "failed" {
                    report.relay.error = Some("unauthorized".into());
                }
            }
            _ => unreachable!(),
        }
    }
    pub(in crate::workspace_view) fn fixture_relay_rotation(&mut self, rotate: bool) {
        let s = &mut self.services;
        let token = if rotate { "fixture-next" } else { "fixture-only" };
        if rotate {
            let key = format!("show-relay-token-{}", s.hosts.relay_token_target);
            assert_eq!(self.switches.pressed.held(&key), Some(true));
        }
        let report = serde_json::from_value(json!({
            "config": {"node_name":"DESKTOP-01", "relay_auth_token":token},
            "effective":{"auth_token":"fixture-token-only"},
            "mobile_pairing":{"reason":"loopback_only","via":"none"}
        })).unwrap();
        s.accept_hosts(report, false);
        assert!(s.hosts.draft.relay_auth_token == token && !s.hosts.reveal_token);
    }

    pub(in crate::workspace_view) fn fixture_advance_relay_field(&mut self) {
        self.services.next_field(false);
    }

    pub(in crate::workspace_view) fn fixture_relay_reply(&mut self) {
        let s = &mut self.services;
        assert!(s.loading && s.hosts.applying.is_some());
        let report = serde_json::from_value(json!({
            "config": {"relay_enabled":true, "relay_url":"https://relay.example", "node_name":"Saved"},
            "effective": {}
        })).unwrap();
        s.loading = false;
        s.accept_hosts(report, true);
        assert_eq!(s.hosts.draft.node_name, "新的名称");
        assert!(s.hosts.applying.is_none() && !self.search.focused);
    }

    pub(in crate::workspace_view) fn relay_input_state(&self) -> (Option<usize>, bool, bool) {
        let s = &self.services;
        (
            s.focus.and_then(HostPage::index),
            s.hosts.reveal_token,
            s.hosts.dirty(),
        )
    }

    pub(in crate::workspace_view) fn fixture_replace_machine(&mut self, replace: bool) {
        assert!(self.services.editor.is_none(), "a stale relay press opened the editor");
        let report = self.services.hosts.report.as_mut().unwrap();
        let machine = &mut report.machines[1];
        if replace {
            let key = relay_machines::RelayTarget::new(machine, &self.remote_hosts).key();
            assert_eq!(self.switches.pressed.held(&key), Some(true));
            assert_eq!(machine.name, "Build");
            machine.name = "Replacement".into();
        } else {
            machine.name = "Build".into();
            let key = relay_machines::RelayTarget::new(machine, &self.remote_hosts).key();
            assert!(self.switches.pressed.held(&key).is_none());
        }
    }

    pub(in crate::workspace_view) fn fixture_deploy_progress(&self) -> (f32, f32) {
        let host = &self.services.hosts;
        (host.progress, host.deploy_height.get().unwrap_or_default())
    }
    pub(in crate::workspace_view) fn fixture_pairing(&mut self, link: &str) {
        let h = &mut self.services.hosts;
        let report = serde_json::from_value(json!({
            "config":{"node_name":"DESKTOP-01"},
            "effective":{"auth_token":"fixture-token-only"},
            "mobile_pairing":{"url":link,"via":"lan"}
        })).unwrap();
        h.accept(report, false);
        assert!(!h.reveal_link && h.selected.is_none());
        self.services.scroll.scroll_to_bottom();
    }
    #[cfg(debug_assertions)]
    pub(in crate::workspace_view) fn fixture_pairing_rect(&self, rows: usize, cut: bool) -> gpui::Bounds<gpui::Pixels> {
        let h = &self.services.hosts;
        let line = h.test_pairing.borrow();
        let bounds = line.as_ref().unwrap().borrow().label_rect(rows, cut);
        bounds
    }
    pub(in crate::workspace_view) fn fixture_hosts(&mut self, name: &str, cx: &mut Context<Self>) {
        use HostAction::*;
        assert!(std::env::var_os("FUGUE_GPUI_DEV_DIR").is_some());
        self.open_settings_page(SettingsTab::RemoteHosts);
        self.search = Default::default();
        self.prefs.language = if name.ends_with("chinese") {
            Language::SimplifiedChinese
        } else {
            Language::English
        };
        self.prefs.dark_mode = name.ends_with("dark");
        let action = |this: &mut Self, act, cx: &mut Context<Self>| {
            this.service_action(Action::Host(act), cx)
        };
        if name.ends_with("-draft") {
            let h = &self.services.hosts;
            assert_eq!(h.draft.relay_url, "relay");
            assert_eq!(h.draft.relay_auth_token, "demo");
            assert_eq!(h.draft.node_name, "pc");
            assert!(h.dirty());
            assert_eq!(
                h.report.as_ref().unwrap().patch(&h.draft).unwrap()["relay_url"],
                "relay"
            );
            self.services.hosts.validation = None;
            self.services.blur();
            self.services.scroll.scroll_to_bottom();
            return;
        }
        if name.ends_with("-deploy") {
            action(self, Revert, cx);
            assert!(!self.services.hosts.dirty());
            self.services.hosts.draft.relay_url = "https://demo.example:9888".into();
            action(self, Deploy, cx);
            assert!(self.services.hosts.command().ends_with("--port 9888"));
            self.services
                .scroll
                .set_offset(gpui::point(px(0.), px(-290.)));
            return;
        }
        if name.ends_with("-add") {
            assert!(self.services.hosts.menu.is_some());
            self.services.hosts.menu = None;
            self.edit_host(None, String::new(), String::new(), cx);
            self.fixture_cancel_import(cx);
            return;
        }
        if name.ends_with("-qr-menu") {
            assert!(
                self.services.editor.as_ref().unwrap().address.is_empty(),
                "stale QR reply filled a different sheet"
            );
            assert!(self.services.editor.as_ref().unwrap().menu.is_none());
            return;
        }
        if name.ends_with("-imported") {
            let editor = self.services.editor.as_ref().unwrap();
            assert_eq!(self.services.focus, Some(Field::HostAddress));
            assert_eq!(editor.address, "http://192.0.2.50:17777");
            assert_eq!(editor.token, "fixture-token-only");
            assert!(!editor.reveal);
            return;
        }
        if name.ends_with("-bare-address") {
            assert!(self.services.editor.is_none());
            self.edit_host(None, String::new(), String::new(), cx);
            self.services.insert("studio.example:17777");
            let editor = self.services.editor.as_ref().unwrap();
            assert_eq!(editor.address, "studio.example:17777");
            assert!(editor.fields().contains(&Field::HostToken));
            self.services.next_field(false);
            assert_eq!(self.services.focus, Some(Field::HostToken));
            return;
        }
        if name.ends_with("-edit") {
            assert!(self.services.editor.is_none());
            action(self, Edit(self.remote_hosts[0].record.id), cx);
            assert_eq!(self.services.editor.as_ref().unwrap().name, "Studio");
            return;
        }
        if name.ends_with("-offline") {
            assert!(self.services.editor.is_none());
            self.services.hosts.menu = None;
            assert_eq!(self.remote_hosts.len(), 1);
            self.remote_hosts.clear();
            eprintln!("Host settings: draft edits, revert, relay discovery, pairing, locks and menu dismissal verified");
        }
        self.services = Default::default();
        if name.ends_with("-reading") {
            self.services.start_page_request(true);
            return;
        }
        let mut c: HostSettings = serde_json::from_value(json!({
            "config":{"node_name":"DESKTOP-01"},
            "effective":{"auth_token":"fixture-token-only"},
            "mobile_pairing":{"reason":"loopback_only","via":"none"}
        }))
        .unwrap();
        let directory = name.contains("-directory");
        if name.ends_with("-connected")
            || name.ends_with("-failed")
            || name.ends_with("-locked")
            || directory
        {
            // Only directory scenarios seed the direct Studio route.
            // Do not let the final unavailable-directory row become the
            // selected host in the independent HTTPS menu/editor checks.
            self.remote_hosts.retain(|v| v.record.address != "http://192.0.2.80:17777");
            if directory {
                if !name.ends_with("-empty") {
                    self.remote_hosts.push(RemoteHostRuntime {
                        record: RemoteHostRecord {
                            id: Uuid::new_v4(),
                            address: "http://192.0.2.80:17777".into(),
                            label: "Studio".into(),
                            kind: RemoteHostKind::Http,
                            token: None,
                        },
                        client: None,
                        status: RemoteHostStatus::Disconnected("Disconnected".into()),
                    });
                }
            }
            c.config.relay_url = "https://relay.example".into();
            c.config.relay_auth_token = "demo-relay-secret".into();
            c.config.relay_enabled = true;
            c.effective.relay_enabled = true;
            c.effective.relay_url = c.config.relay_url.clone();
            c.relay.state = "connected".into();
            c.relay.public_url = Some("https://relay.example/t/fixture_1".into());
            c.set_nodes("https://relay.example",serde_json::from_value(json!([
               {"tunnelId":"demo_1234","relayPath":"/t/demo_1234","name":"Studio","os":"macos","serverVersion":"0.1.0","capabilities":["server"],"directUrls":["http://192.0.2.80:17777/"],"connectedAt":time::OffsetDateTime::now_utc().unix_timestamp()-7300},
               {"tunnelId":"demo_5678","relayPath":"/t/demo_5678","name":"Build","os":"linux","serverVersion":"0.1.0","capabilities":["server"],"directUrls":["http://192.0.2.81:17777/"],"authRequired":true},
               {"tunnelId":"demo_9123","relayPath":"/t/demo_9123","name":"Office workstation","os":"Windows","capabilities":["server"],"directUrls":["https://desk.local:4444/"],"authRequired":false}
            ])).unwrap());
            if name.ends_with("-empty") {
                c.machines.clear()
            }
            if !directory {
                c.machines.truncate(2)
            }
            if name.ends_with("-locked") {
                c.overridden = vec![
                    "relay_url".into(),
                    "node_name".into(),
                    "relay_auth_token".into(),
                ]
            }
            if name.ends_with("-failed") {
                c.relay.state = "failed".into();
                c.relay.error = Some("unauthorized".into());
                c.discovery_error=Some("The relay refused the access token, so it does not list its machines. Check Relay access token above.");
                c.machines.clear()
            }
        }
        if name.ends_with("-remove") {
            assert!(self.remote_hosts.is_empty());
            let id = Uuid::new_v4();
            self.remote_hosts.push(RemoteHostRuntime {
                record: RemoteHostRecord {
                    id,
                    address: "https://demo.example".into(),
                    label: "Studio".into(),
                    token: None,
                    kind: RemoteHostKind::Https,
                },
                client: None,
                status: RemoteHostStatus::Disconnected("Disconnected".into()),
            });
            let mut menu = HostMenu::new(
                rows::HostTarget::new(&self.remote_hosts.last().unwrap().record),
                gpui::point(px(400.), px(219.)),
                Some(false),
            );
            menu.selected = Some(2);
            self.services.hosts.menu = Some(menu);
        }
        if name.ends_with("-loopback-fixed") {
            c.mobile_pairing.lan_locked = true;
        }
        if name.ends_with("-lan") || name.ends_with("-connected") {
            let relay = name.ends_with("-connected");
            c.mobile_pairing.url = Some(
                if relay {
                    "https://relay.example/t/fixture_1/mobile?token=fixture-token-only"
                } else {
                    "http://192.0.2.50:17777/mobile?token=fixture-token-only"
                }
                .into(),
            );
            c.mobile_pairing.via = if relay { "relay" } else { "lan" }.into();
        }
        self.services.hosts.accept(c, false);
        if name.ends_with("-lan-saving") || name.ends_with("-lan-rejected") {
            let page = &mut self.services.hosts;
            page.begin_lan_update();
            let rejected = name.ends_with("-lan-rejected");
            if rejected {
                page.lan_rejected();
            }
            assert_eq!(page.current_pairing_action(&Lan(page.pairing_target)), rejected);
            assert!(page.current_pairing_action(&Copy(CopyKind::Token, page.token_target)));
            self.services.scroll.scroll_to_bottom();
            return;
        }
        if name.ends_with("-loopback") || name.ends_with("-loopback-fixed") {
            let page = &self.services.hosts;
            assert_eq!(page.current_pairing_action(&Lan(page.pairing_target)), name.ends_with("-loopback"));
            assert!(page.current_pairing_action(&Copy(CopyKind::Token, page.token_target)));
        }
        if name.ends_with("-lan") || name.ends_with("-connected") {
            let id = self.services.hosts.pairing_target;
            action(self, RevealLink(id), cx);
            assert!(self.services.hosts.reveal_link);
            self.services.blur();
            assert!(!self.services.hosts.reveal_link);
        }
        if directory && matches!(name.rsplit('-').next(), Some("loading" | "refreshing" | "unavailable")) {
            let page = &mut self.services.hosts;
            if name.ends_with("-loading") {
                page.report.as_mut().unwrap().machines.clear();
            }
            let (id, base, _) = page.begin_directory().unwrap();
            assert!(page.begin_directory().is_none());
            if name.ends_with("-unavailable") {
                assert!(page.finish_directory(id, &base, Err("Could not load machines on the relay.")));
            }
            assert_eq!(page.report.as_ref().unwrap().machines.is_empty(), name.ends_with("-loading"));
            assert!(!self.services.loading && self.services.error.is_none());
        }
        if directory {
            self.services
                .scroll
                .set_offset(gpui::point(px(0.), px(-490.)));
        }
        if name.ends_with("-offline") {
            self.services.hosts.report = None;
            self.services.error = Some("Fugue Server is not running.".into());
        }
        if matches!(
            name,
            "settings-remoteHosts-range"
                | "settings-remoteHosts-token"
                | "settings-remoteHosts-name"
        ) {
            let (key, text, first, last) = match name {
                "settings-remoteHosts-range" => {
                    (Field::RelayAddress, "https://relay.example:8765", 8, 13)
                }
                "settings-remoteHosts-token" => (Field::RelayToken, "fixture-only", 4, 4),
                _ => (Field::RelayName, "工作站 🖥️", 0, 3),
            };
            self.service_action(Action::Focus(key), cx);
            let (line, s, secret) = self.services.active_line().unwrap();
            line.focus(s, true);
            line.commit(s, None, text, secret);
            line.move_key(s, "home", false, false);
            for _ in 0..first {
                line.move_key(s, "right", false, false);
            }
            for _ in first..last {
                line.move_key(s, "right", false, true);
            }
            if !secret {
                assert_eq!(
                    &s[line.selected(s)],
                    if first == 0 { "工作站" } else { "relay" }
                );
            }
            return;
        }
        if name.ends_with("-locked") {
            let target = self.services.hosts.relay_token_target;
            action(self, RevealToken(target), cx);
            assert!(!self.services.hosts.reveal_token);
        }
        if name.ends_with("-invalid") {
            action(self, Toggle, cx);
            action(self, Apply, cx);
            assert!(self.services.hosts.validation.is_some());
            self.service_action(Action::Focus(Field::RelayAddress), cx);
            self.services
                .scroll
                .set_offset(gpui::point(px(0.), px(-220.)));
        } else if name.ends_with("-lan")
            || name.ends_with("-loopback")
            || name.ends_with("-loopback-fixed")
            || name.ends_with("-connected")
            || name.ends_with("-failed")
        {
            self.services.scroll.scroll_to_bottom();
        } else if name.ends_with("-locked") {
            self.services
                .scroll
                .set_offset(gpui::point(px(0.), px(-220.)));
        }
    }
}
