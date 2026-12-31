//! Selectable values in the local server form. Keep the selection in byte
//! offsets on the displayed value, never in an editable field or the IME.
use super::*;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Label {
    Log,
    Config,
    Listening,
    Token,
    Status,
    PortError,
    ListenerError,
    ServerError,
    StatusError,
    ConnectionReason,
}

impl Label {
    fn text(self, report: &Snapshot, page: &Page, language: Language) -> String {
        match self {
            Self::ConnectionReason => page.labels.reason.clone(),
            Self::Log => report
                .log_path()
                .unwrap_or_default()
                .to_string_lossy()
                .into_owned(),
            Self::Config => report.settings.path.to_string_lossy().into_owned(),
            Self::Listening => report.settings.http.listening.clone().unwrap_or_default(),
            Self::Token if page.reveal => report.settings.effective.auth_token.clone(),
            Self::Token => "••••••••••••".into(),
            Self::Status => report.status(language),
            Self::StatusError => report.status_issue
                .map(|issue| language.text(issue.label()).to_owned())
                .unwrap_or_default(),
            Self::ServerError => page.failure_text().unwrap_or_default().to_owned(),
            Self::ListenerError => report.settings.http.error.clone().unwrap_or_default(),
            Self::PortError => {
                let value = page.port.trim();
                if language.is_chinese() {
                    format!("“{value}”的端口无效。端口范围为 1 到 65535。")
                } else {
                    format!("“{value}” has an invalid port. Ports are 1 to 65535.")
                }
            }
        }
    }
}

#[derive(Default)]
pub(super) struct Selection {
    active: Option<Label>,
    language: Language,
    reason: String,
    lines: [settings_line::Line; Label::ConnectionReason as usize + 1],
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    test_copy: Option<String>,
}

impl Selection {
    pub(super) fn status_changed(&self, page: &Page, new: &Snapshot) -> bool {
        matches!(self.active, Some(Label::Status | Label::StatusError | Label::Log))
            && self.changed(page, new)
    }

    pub(super) fn changed(&self, page: &Page, new: &Snapshot) -> bool {
        self.active.is_some_and(|id| {
            if id == Label::PortError {
                return !page.invalid;
            }
            page.report.as_ref().is_none_or(|old| {
                id.text(old, page, self.language) != id.text(new, page, self.language)
            })
        })
    }
}

impl Page {
    pub(super) fn deselect_error(&mut self) {
        if matches!(self.labels.active, Some(Label::ServerError | Label::StatusError)) {
            self.deselect();
        }
    }

    pub(in crate::workspace_view::server_ui) fn deselect(&mut self) {
        if let Some(id) = self.labels.active.take() {
            self.labels.lines[id as usize].focus("", false);
        }
    }

    pub(in crate::workspace_view::server_ui) fn hide_text(&mut self) {
        self.deselect();
        self.reveal = false;
        // Discard the previously shaped, potentially unmasked line as well.
        self.labels.lines[Label::Token as usize] = Default::default();
    }

    fn label_value(&self, id: Label) -> Option<String> {
        // Connection errors can precede the first successful server.info.
        if id == Label::ConnectionReason {
            return Some(self.labels.reason.clone());
        }
        Some(id.text(self.report.as_ref()?, self, self.labels.language))
    }

    fn selected_label(&self) -> Option<String> {
        let id = self.labels.active?;
        let text = self.label_value(id)?;
        let range = self.labels.lines[id as usize].selected(&text);
        (!range.is_empty()).then(|| text[range].to_owned())
    }

    pub(super) fn copy_value(&mut self, text: String, cx: &mut Context<FugueWorkspace>) {
        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
        if std::env::var_os("FUGUE_GPUI_DEV_DIR").is_some() {
            self.labels.test_copy = Some(text);
            return;
        }
        cx.write_to_clipboard(ClipboardItem::new_string(text));
    }

    pub(in crate::workspace_view::server_ui) fn label_key(
        &mut self,
        key: &gpui::Keystroke,
        cx: &mut Context<FugueWorkspace>,
    ) -> bool {
        let Some(id) = self.labels.active else {
            return false;
        };
        let mods = key.modifiers;
        match key.key.as_str() {
            "escape" => self.deselect(),
            "c" if mods == gpui::Modifiers::control() => {
                if let Some(text) = self.selected_label() {
                    self.copy_value(text, cx);
                }
            }
            "a" if mods == gpui::Modifiers::control() => {
                let Some(text) = self.label_value(id) else {
                    return false;
                };
                self.labels.lines[id as usize].focus(&text, true);
            }
            "left" | "right" | "home" | "end" if !mods.alt && !mods.platform => {
                let Some(text) = self.label_value(id) else {
                    return false;
                };
                self.labels.lines[id as usize].move_key(&text, &key.key, mods.control, mods.shift);
            }
            _ => return false,
        }
        cx.notify();
        true
    }
}

impl State {
    pub(in crate::workspace_view) fn drag_local_text(&mut self, e: &MouseMoveEvent) -> bool {
        let page = &mut self.local;
        let Some(id) = page.labels.active else {
            return false;
        };
        if !page.labels.lines[id as usize].dragging() {
            return false;
        }
        let Some(text) = page.label_value(id) else {
            return false;
        };
        page.labels.lines[id as usize].drag(&text, e)
    }

    pub(in crate::workspace_view) fn release_local_text(&mut self) {
        if let Some(id) = self.local.labels.active {
            self.local.labels.lines[id as usize].release();
        }
    }
}

impl FugueWorkspace {
    pub(super) fn local_label(
        &self,
        report: &Snapshot,
        id: Label,
        cx: &mut Context<Self>,
    ) -> impl IntoElement {
        let text = id.text(report, &self.services.local, self.prefs.language);
        self.selectable_value(id, text, cx)
    }

    pub(super) fn connection_reason(
        &self,
        reason: &str,
        cx: &mut Context<Self>,
    ) -> impl IntoElement {
        self.selectable_value(Label::ConnectionReason, reason.into(), cx)
    }

    fn selectable_value(
        &self,
        id: Label,
        text: String,
        cx: &mut Context<Self>,
    ) -> impl IntoElement {
        let t = self.theme();
        let page = &self.services.local;
        let language = self.prefs.language;
        let path = matches!(id, Label::Log | Label::Config);
        let reason = (id == Label::ConnectionReason).then(|| text.clone());
        let color = if id == Label::Token {
            t.foreground
        } else {
            t.secondary
        };
        let line = &page.labels.lines[id as usize];
        let highlight = t.accent_solid.opacity(0.3);
        let value = div().min_w_0().cursor_text();
        let value = match id {
            Label::ConnectionReason => value
                .text_size(px(11.))
                .line_height(px(14.))
                .text_center()
                .text_color(t.secondary)
                .child(line.wrapped_label(&text, highlight)),
            // The revealed token is selectable in full. Keep the label at
            // the trailing edge when it fits and let long tokens grow the row.
            Label::Token if page.reveal => value
                .flex_1()
                .flex()
                .justify_end()
                .child(div().min_w_0().max_w_full().whitespace_normal()
                    .font_family("Consolas")
                    .text_size(px(12.))
                    .line_height(px(18.))
                    .text_color(color)
                    .child(line.wrapped_label(&text, highlight))),
            Label::Status => value
                .text_size(px(11.))
                .line_height(px(14.))
                .font_weight(FontWeight::MEDIUM)
                .text_color(t.secondary)
                .line_clamp(2)
                .child(line.wrapped_label(&text, highlight)),
            Label::PortError | Label::ListenerError | Label::ServerError | Label::StatusError => value
                .flex_1()
                .text_size(px(11.))
                .line_height(px(14.))
                .text_color(rgb(0xd04d48))
                .child(line.wrapped_label(&text, highlight)),
            _ => value
                .flex_1()
                .h(px(18.))
                .overflow_hidden()
                .font_family("Consolas")
                .child(line.readonly_label(
                    &text,
                    if path { 11. } else { 12. },
                    color,
                    highlight,
                    gpui::TextAlign::Right,
                )),
        };
        value
            .id(("local-value", id as usize))
            .when(path, |d| {
                d.tooltip(move |_, cx| update_notice::detail(text.clone(), t, cx))
            })
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(move |v, e, _, cx| {
                    v.search.blur();
                    // The selected error belongs to the offline page. Do not
                    // steal the saved field of a suspended host or task sheet.
                    if id != Label::ConnectionReason {
                        v.services.blur_line();
                        v.services.focus = None;
                    }
                    let page = &mut v.services.local;
                    if page.labels.active != Some(id) {
                        page.deselect();
                        page.labels.active = Some(id);
                    }
                    page.labels.language = language;
                    if let Some(reason) = &reason {
                        page.labels.reason.clone_from(reason);
                    }
                    let Some(text) = page.label_value(id) else {
                        return;
                    };
                    page.labels.lines[id as usize].down(&text, e);
                    cx.notify();
                }),
            )
            .on_mouse_down_out(cx.listener(move |v, _, _, cx| {
                if v.services.local.labels.active == Some(id) {
                    v.services.local.deselect();
                    cx.notify();
                }
            }))
    }
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl State {
    pub(in crate::workspace_view) fn check_token_controls(&mut self, reveal: bool, copied: bool) {
        assert_eq!(self.local.reveal, reveal);
        assert_eq!(self.local.copied.is_some(), copied);
        if copied {
            assert!(self.local.labels.test_copy.take().as_deref() == Some("fixture-only"));
        }
    }
    pub(in crate::workspace_view) fn rotate_held_token(&mut self, copy: bool) {
        let token = if copy { "copy-fixture" } else { "show-fixture" };
        self.local.fixture("server.set_config", json!({"auth_token": token}));
    }

    pub(in crate::workspace_view) fn check_cancelled_token(&mut self) {
        self.check_token_controls(false, false);
        assert!(self.local.labels.test_copy.is_none());
    }

    pub(in crate::workspace_view) fn fixture_long_token(&mut self) {
        let report = self.local.report.as_mut().unwrap();
        report.settings.effective.auth_token = "0123456789abcdef".repeat(8);
        self.local.loaded = Some(Instant::now());
    }
    pub(in crate::workspace_view) fn wrapped_token(&self) -> gpui::Bounds<Pixels> {
        assert!(self.local.reveal);
        let bounds = self.local.labels.lines[Label::Token as usize].wrapped_bounds();
        assert!(bounds.size.height >= px(54.), "long token should span at least three lines");
        bounds
    }
    pub(in crate::workspace_view) fn check_token_range(&self) {
        let part = self.local.selected_label().expect("selected token text");
        let token = self.local.label_value(Label::Token).unwrap();
        assert!(part.len() >= 4 && part.len() <= 14 && token.contains(&part));
        let line = &self.local.labels.lines[Label::Token as usize];
        let selected = line.selected(&token);
        assert!(selected.start > 0 && selected.end < token.len());
    }
    pub(in crate::workspace_view) fn fixture_long_path(&mut self) {
        let r = self.local.report.as_mut().unwrap();
        r.settings.path = PathBuf::from(
            r"C:\Fugue Dev\工作区\very-long-directory\configuration\other-directory\Fugue\server-config.json",
        );
        self.local.loaded = Some(Instant::now());
    }
    pub(in crate::workspace_view) fn label_drag(&self, name: &str) -> (f32, f32, f32) {
        let id = match name {
            "invalid" => Label::PortError,
            "save-error" => Label::ServerError,
            "status-error" => Label::StatusError,
            "error" => Label::ListenerError,
            "reason" => Label::ConnectionReason,
            _ => unreachable!(),
        };
        let bounds = self.local.labels.lines[id as usize].wrapped_bounds();
        let x = f32::from(bounds.left());
        (x + 8., x + 76., f32::from(bounds.top()) + 7.)
    }

    pub(in crate::workspace_view) fn check_label(&mut self, name: &str) {
        let id = match name {
            "reason" => Label::ConnectionReason,
            "status" => Label::Status,
            "invalid" => Label::PortError,
            "save-error" => Label::ServerError,
            "status-error" => Label::StatusError,
            "error" => Label::ListenerError,
            "log" => Label::Log,
            "config" => Label::Config,
            "listener" => Label::Listening,
            "mask" | "token" => Label::Token,
            "clear" => {
                assert!(self.local.labels.active.is_none());
                return;
            }
            _ => unreachable!(),
        };
        assert_eq!(self.local.labels.active, Some(id));
        let expected = self.local.label_value(id).unwrap();
        let copied = self.local.labels.test_copy.take().unwrap();
        assert!(copied == expected, "Unexpected copy from {name}");
        assert!(self.focus.is_none());
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn selected(id: Label) -> Page {
        let mut page = Page::default();
        page.fixture("server.get_config", json!({}));
        page.labels.active = Some(id);
        page.labels.language = Language::English;
        let text = id.text(page.report.as_ref().unwrap(), &page, page.labels.language);
        page.labels.lines[id as usize].focus(&text, true);
        page
    }

    #[test]
    fn metadata_updates_leave_configuration_selections_intact() {
        for id in [Label::Config, Label::Listening, Label::Token, Label::Status] {
            let mut state = State::default();
            state.local = selected(id);
            let prior = state.local.selected_label();
            assert!(prior.is_some());
            state.local.refreshing = true;
            state.local.report.as_mut().unwrap().status_pending = true;
            assert!(state.accept_local_status(state.generation, state.connection_epoch, state.local.request,
                Ok(json!({"server_pid": 777}))));
            if id == Label::Status {
                assert!(state.local.selected_label().is_none());
            } else {
                assert_eq!(state.local.selected_label(), prior);
            }
        }
    }

    #[test]
    fn selected_status_warning_survives_identical_refresh_and_clears_on_recovery() {
        let mut page = selected(Label::StatusError);
        let timeout = || {
            let mut fixture = Page::default();
            fixture.fixture("server.get_config", json!({}));
            Snapshot::with_status(fixture.report.unwrap().settings,
                Err(anyhow::anyhow!("RPC `server.info` timed out")))
        };
        page.report = Some(timeout());
        let warning = ConnectIssue::Timeout.label();
        page.labels.lines[Label::StatusError as usize].focus(warning, true);
        page.accept(timeout());
        assert_eq!(page.selected_label().as_deref(), Some(warning));
        page.fixture("server.get_config", json!({}));
        assert!(page.selected_label().is_none());
    }

    #[test]
    fn offline_reason_needs_no_snapshot_and_clears_on_retry_or_reconnect() {
        let mut state = State::default();
        state.disconnected();
        for retry in [true, false] {
            let page = &mut state.local;
            assert!(page.report.is_none());
            let reason = "本机 Fugue Server 已离线。";
            page.labels.active = Some(Label::ConnectionReason);
            page.labels.reason = reason.into();
            page.labels.lines[Label::ConnectionReason as usize].focus(reason, true);
            assert_eq!(page.selected_label().as_deref(), Some(reason));
            if retry {
                state.begin_connection();
                state.disconnected();
            } else {
                state.reconnected(SettingsTab::Server);
            }
            assert!(state.local.selected_label().is_none());
        }
    }

    #[test]
    fn status_matches_the_active_language_and_clears_stale_selections() {
        let mut p = selected(Label::Status);
        assert_eq!(
            p.selected_label().as_deref(),
            Some("Running · v0.1.0 · up 1m 35s · pid 42")
        );
        let mut next = selected(Label::Status).report.unwrap();
        next.version = Some(String::new());
        next.uptime_seconds = Some(90123);
        assert_eq!(
            next.status(Language::English),
            "Running · up 1d 1h · pid 42"
        );
        assert!(next
            .status(Language::SimplifiedChinese)
            .contains("已运行 1天 1小时"));
        p.accept(next);
        assert!(p.selected_label().is_none());
    }

    #[test]
    fn errors_are_copied_without_the_icon_and_cleared_when_resolved() {
        let mut p = selected(Label::PortError);
        p.invalid = true;
        p.port = "65536".into();
        assert_eq!(
            p.selected_label().as_deref(),
            Some("“65536” has an invalid port. Ports are 1 to 65535.")
        );
        p.fixture("server.set_config", json!({"http_port": 7777}));
        assert!(p.selected_label().is_none());
        let mut p = selected(Label::ListenerError);
        p.report.as_mut().unwrap().settings.http.error = Some("端口被占用".into());
        p.labels.lines[Label::ListenerError as usize].focus("端口被占用", true);
        assert_eq!(p.selected_label().as_deref(), Some("端口被占用"));
        p.fixture("server.get_config", json!({}));
        assert!(p.selected_label().is_none());
    }

    #[test]
    fn selected_write_error_is_cleared_on_edit_or_replacement() {
        let mut p = selected(Label::Status);
        p.rejected("保存失败".into());
        p.labels.active = Some(Label::ServerError);
        p.labels.lines[Label::ServerError as usize].focus("保存失败", true);
        assert_eq!(p.selected_label().as_deref(), Some("保存失败"));
        p.begin(true, false, &json!({"node_name": "test"}));
        p.rejected("Read only".into());
        assert!(p.selected_label().is_none());
        p.labels.active = Some(Label::ServerError);
        p.labels.lines[Label::ServerError as usize].focus("Read only", true);
        p.edited(Field::NodeName);
        assert!(p.selected_label().is_none());
    }

    #[test]
    fn masked_selection_never_contains_the_token_and_hiding_clears_it() {
        let mut p = selected(Label::Token);
        assert_eq!(p.selected_label().as_deref(), Some("••••••••••••"));
        p.deselect();
        p.reveal = true;
        p.labels.active = Some(Label::Token);
        p.labels.lines[Label::Token as usize].focus("fixture-only", true);
        assert_eq!(p.selected_label().as_deref(), Some("fixture-only"));
        p.hide_text();
        assert!(p.selected_label().is_none() && !p.reveal);
        assert!(p.labels.lines[Label::Token as usize]
            .selected("fixture-only")
            .is_empty());
    }

    #[test]
    fn polling_keeps_selected_text_only_while_the_value_matches() {
        let mut p = selected(Label::Listening);
        p.fixture("server.get_config", json!({}));
        assert_eq!(p.selected_label().as_deref(), Some("127.0.0.1:17777"));
        p.fixture("server.set_config", json!({"http_port": 12345}));
        assert!(p.selected_label().is_none());
        let mut p = selected(Label::Config);
        p.fixture("server.set_config", json!({"allow_lan": true}));
        assert!(p.selected_label().unwrap().ends_with("server-config.json"));
    }
}
