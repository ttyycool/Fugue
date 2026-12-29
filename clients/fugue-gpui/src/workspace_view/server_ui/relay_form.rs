//! Relay edits survive status reads and replies to earlier writes. The
//! value sent to the daemon can differ from the draft (e.g. trimmed URL).
use super::*;

pub(super) enum Issue {
    Save(String),
    Refresh(String),
}

const FIELDS: [(Field, &str); 3] = [
    (Field::RelayAddress, "relay_url"),
    (Field::RelayToken, "relay_auth_token"),
    (Field::RelayName, "node_name"),
];

fn text(draft: &Relay, field: Field) -> &str {
    match field {
        Field::RelayAddress => &draft.relay_url,
        Field::RelayToken => &draft.relay_auth_token,
        Field::RelayName => &draft.node_name,
        _ => unreachable!(),
    }
}

fn update(draft: &mut Relay, field: Field, new: &str) {
    let value = match field {
        Field::RelayAddress => &mut draft.relay_url,
        Field::RelayToken => &mut draft.relay_auth_token,
        Field::RelayName => &mut draft.node_name,
        _ => unreachable!(),
    };
    new.clone_into(value);
}

impl HostPage {
    pub(in crate::workspace_view::server_ui) fn editable(&self, key: Field) -> bool {
        Self::index(key)
            .is_some_and(|i| self.report.as_ref().is_some_and(|r| !r.locked(FIELDS[i].1)))
    }

    pub(in crate::workspace_view::server_ui) fn begin_apply(&mut self) {
        self.applying = Some(Instant::now());
        self.submitted = Some(self.draft.clone());
        self.issue = None;
    }

    pub(in crate::workspace_view::server_ui) fn rejected(&mut self, reason: String) {
        self.submitted = None;
        self.applying = None;
        self.issue = Some(Issue::Save(reason));
    }

    pub(in crate::workspace_view::server_ui) fn read_failed(&mut self, reason: String) {
        if let LanUpdate::Checking(at) = self.lan_update {
            if at.elapsed() >= Duration::from_secs(10) {
                self.lan_update = LanUpdate::Unconfirmed;
                self.pairing_target = local::next_target();
            }
            return;
        }
        if !matches!(self.issue, Some(Issue::Save(_))) {
            self.issue = Some(Issue::Refresh(reason));
        }
    }

    pub(super) fn message(&self) -> Option<&str> {
        match &self.issue {
            Some(Issue::Save(text) | Issue::Refresh(text)) => Some(text),
            None => None,
        }
    }

    pub(in crate::workspace_view::server_ui) fn edited(&mut self, field: Field) {
        if field == Field::RelayToken {
            self.relay_token_target = local::next_target();
        }
        if self.deferred == Some(field) {
            self.deferred = None;
        }
        self.clear_error();
    }

    pub(super) fn revert(&mut self) {
        self.relay_token_target = local::next_target();
        if let Some(report) = &self.report {
            self.draft = report.config.clone();
        }
        if self.applying.is_some() {
            // Revert discards drafts, including edits made after Apply.
            // Follow the pending reply unless the user edits again.
            self.submitted = Some(self.draft.clone());
        }
        self.deferred = None;
        self.fields = Default::default();
        self.clear_error();
        self.hide_secrets();
    }

    pub(super) fn merge_form(&mut self, report: &HostSettings, applied: bool) {
        let sent = self.submitted.take_if(|_| applied);
        if self.report.is_none() || applied {
            self.relay_token_target = local::next_target();
        }
        if applied {
            self.applying = None;
            self.clear_error();
            self.reveal_token = false;
        }
        if matches!(self.issue, Some(Issue::Refresh(_))) {
            self.issue = None;
        }
        let old = sent
            .as_ref()
            .or_else(|| self.report.as_ref().map(|r| &r.config));
        let next = &report.config;
        if report.locked("relay_url")
            || old.is_none_or(|o| o.relay_enabled == self.draft.relay_enabled)
        {
            self.draft.relay_enabled = next.relay_enabled;
        }
        for (i, (key, name)) in FIELDS.into_iter().enumerate() {
            let current = text(&self.draft, key);
            let incoming = text(next, key);
            let locked = report.locked(name);
            let edited = old.is_some_and(|o| text(o, key) != current)
                || key == Field::RelayToken && self.token_edited_offline;
            if !locked && (edited || current == incoming) {
                continue;
            }
            if !locked && self.fields[i].marked(current).is_some() {
                // Marked text is drawn over the committed value. Replacing
                // its backing string mid-composition invalidates its range.
                self.deferred = Some(key);
                continue;
            }
            if self.deferred == Some(key) {
                self.deferred = None;
            }
            if key == Field::RelayToken {
                self.relay_token_target = local::next_target();
                self.reveal_token = false;
            }
            update(&mut self.draft, key, incoming);
            self.fields[i] = Default::default();
            self.fields[i].focus(incoming, true);
        }
        if report.locked("relay_url") {
            self.validation = None;
        }
        self.token_edited_offline = false;
    }

    pub(in crate::workspace_view::server_ui) fn settle_input(&mut self) {
        let Some(key) = self.deferred else { return };
        let Some(report) = &self.report else { return };
        let i = Self::index(key).unwrap();
        if self.fields[i].marked(text(&self.draft, key)).is_some() {
            return;
        }
        // A commit clears deferred in edited(). On cancellation use the
        // latest report, even if multiple refreshes have arrived since.
        self.deferred = None;
        let incoming = text(&report.config, key);
        update(&mut self.draft, key, incoming);
        if key == Field::RelayToken {
            self.relay_token_target = local::next_target();
            self.reveal_token = false;
        }
        self.fields[i] = Default::default();
        self.fields[i].focus(incoming, true);
    }

    pub(super) fn changed_from(&self, config: &Relay) -> bool {
        self.draft.relay_enabled != config.relay_enabled
            || FIELDS.into_iter().any(|(field, _)| {
                self.deferred != Some(field) && text(&self.draft, field) != text(config, field)
            })
    }
}

impl State {
    pub(in crate::workspace_view::server_ui) fn accept_hosts(
        &mut self,
        report: HostSettings,
        applied: bool,
    ) {
        self.hosts.accept(report, applied);
        if self
            .focus
            .is_some_and(|key| HostPage::index(key).is_some() && !self.hosts.editable(key))
        {
            self.blur();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn response(name: &str) -> HostSettings {
        serde_json::from_value(json!({
            "config":{"relay_url":"https://relay.example", "node_name":name},
            "effective":{"node_name":name}
        }))
        .unwrap()
    }

    #[test]
    fn relay_reveal_tracks_the_displayed_value_through_refresh_edit_and_revert() {
        let report = |token: &str| {
            let mut r = response("Original");
            r.config.relay_auth_token = token.into();
            r
        };
        let eye = |s: &State| Action::Host(HostAction::RevealToken(s.hosts.relay_token_target));
        let mut s = State::default();
        s.accept_hosts(report("first"), false);
        let held = eye(&s);
        s.accept_hosts(report("first"), false);
        assert!(s.allows_action(&held));
        s.accept_hosts(report("second"), false);
        s.accept_hosts(report("first"), false);
        assert!(!s.allows_action(&held));

        let held = eye(&s);
        s.focus = Some(Field::RelayToken);
        let (line, text, _) = s.active_line().unwrap();
        line.focus(text, true);
        assert!(s.commit_line(None, "draft"));
        assert!(!s.allows_action(&held));
        let draft = eye(&s);
        s.accept_hosts(report("third"), false);
        assert!(s.allows_action(&draft));
        assert!(s.hosts.draft.relay_auth_token == "draft");
        s.hosts.revert();
        assert!(!s.allows_action(&draft));
        assert!(s.hosts.draft.relay_auth_token == "third");
        let held = eye(&s);
        s.hosts.disconnected();
        s.accept_hosts(report("third"), false);
        assert!(!s.allows_action(&held));
    }

    #[test]
    fn saving_permits_drafts_but_never_a_second_apply() {
        let mut s = State::default();
        s.accept_hosts(response("Original"), false);
        s.hosts.draft.node_name = " Submitted ".into();
        s.hosts.draft.relay_enabled = true;
        s.hosts.begin_apply();
        s.loading = true;
        assert!(s.allows_action(&Action::Focus(Field::RelayName)));
        assert!(s.allows_action(&Action::Host(HostAction::Revert)));
        assert!(!s.allows_action(&Action::Host(HostAction::Apply)));
        s.next_field(true);
        assert_eq!(s.focus, Some(Field::RelayName));
        assert!(s.commit_line(None, "Original"));
        s.hosts.draft.relay_enabled = false;
        let mut saved = response("Submitted");
        saved.config.relay_enabled = true;
        s.loading = false;
        s.accept_hosts(saved, true);
        assert!(s.hosts.applying.is_none() && s.hosts.submitted.is_none());
        assert_eq!(s.focus, Some(Field::RelayName));
        assert_eq!(s.hosts.draft.node_name, "Original");
        assert!(!s.hosts.draft.relay_enabled && s.hosts.dirty());
        assert!(s.allows_action(&Action::Host(HostAction::Apply)));
    }

    #[test]
    fn unchanged_submission_accepts_normalization_and_revert_follows_the_reply() {
        for revert in [false, true] {
            let mut h = HostPage::default();
            h.accept(response("Old"), false);
            h.draft.node_name = " Saved ".into();
            h.begin_apply();
            if revert {
                h.draft.node_name = "Other".into();
                h.revert();
            }
            h.accept(response("Saved"), true);
            assert_eq!(h.draft.node_name, "Saved");
            assert!(!h.dirty());
        }
    }

    #[test]
    fn refresh_during_marked_text_uses_the_latest_report_only_on_cancel() {
        for commit in [false, true] {
            let mut s = State::default();
            s.accept_hosts(response("Old"), false);
            s.next_field(true);
            let (line, value, _) = s.active_line().unwrap();
            line.mark(value, None, "主机", Some(2..2));
            for name in ["First", "Second"] {
                s.accept_hosts(response(name), false);
                s.hosts.settle_input();
                let (line, value, _) = s.active_line().unwrap();
                assert_eq!(line.marked(value), Some(0..2));
                assert!(!s.hosts.dirty());
            }
            if commit {
                assert!(s.commit_line(None, "主机"));
            }
            s.blur_line();
            assert_eq!(
                s.hosts.draft.node_name,
                if commit { "主机" } else { "Second" }
            );
            assert_eq!(s.hosts.dirty(), commit);
            assert_eq!(s.focus, Some(Field::RelayName));
        }
    }

    #[test]
    fn changed_override_or_disconnect_releases_the_pending_form() {
        let mut s = State::default();
        s.accept_hosts(response("Old"), false);
        s.next_field(true);
        s.hosts.begin_apply();
        let mut next = response("Locked");
        next.overridden.push("node_name".into());
        s.accept_hosts(next, true);
        assert_eq!(s.focus, None);
        assert_eq!(s.hosts.draft.node_name, "Locked");
        assert!(!s.allows_action(&Action::Focus(Field::RelayName)));
        s.hosts.begin_apply();
        s.disconnected();
        assert!(s.hosts.applying.is_none() && s.hosts.submitted.is_none());
    }

    #[test]
    fn retained_settings_do_not_clear_write_errors_or_drafts() {
        let mut h = HostPage::default();
        h.accept(response("Old"), false);
        h.draft.node_name = "Unsaved".into();
        h.begin_apply();
        h.rejected("Access denied".into());
        h.read_failed("Timeout".into());
        h.accept(response("Retained"), false);
        assert_eq!(h.message(), Some("Access denied"));
        assert_eq!(h.draft.node_name, "Unsaved");
        h.revert();
        assert_eq!(h.message(), None);
        assert_eq!(h.draft.node_name, "Retained");
        h.read_failed("Timeout".into());
        h.accept(response("Recovered"), false);
        assert_eq!(h.message(), None);
        assert_eq!(h.draft.node_name, "Recovered");
    }
}
