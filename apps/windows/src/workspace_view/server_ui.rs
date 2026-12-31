//! Shared controls for Integrations and Scheduled Tasks.
use super::*;
use crate::language::Language;
use crate::{agents::Agent, server_settings::*};
use serde_json::{json, Value};
use std::time::Instant;
pub(super) mod feishu;
mod grants;
mod oauth;
mod server_bot;
mod host_editor;
mod hosts;
#[cfg(feature = "agents-ui")]
pub(super) use hosts::HostTarget;
mod link_qr;
mod local;
mod integrations;
mod agent_commands;
mod routes;
mod web_shell;
mod web_commands;
use feishu::{Audit, BotWrite, Chat, EditBot, Options};
use hosts::{HostAction, HostPage};
mod schedules;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Field {
    Port,
    NodeName,
    ChatId,
    Footer,
    Refresh,
    HostAddress,
    HostName,
    HostToken,
    RelayAddress,
    RelayToken,
    RelayName,
    TabTemplate,
    CommandText,
    CommandName,
    CommandFolder,
    AppId,
    Secret,
    RouteFilter,
    Name,
    Prompt,
    Script,
    TaskIdle,
    Cwd,
    Cron,
    Zone,
    Minutes,
    At,
    Target,
    Model,
    Effort,
    Title,
    DefaultTarget,
    DefaultTitle,
    DefaultZone,
    Idle,
    Limit,
    Threshold,
    Workspace,
}
// std::array only implements Default through length 32. Build one
// editor per field directly on the heap, including the two server inputs.
struct FormLines(Box<[settings_line::Line]>);

impl Default for FormLines {
    fn default() -> Self {
        Self((0..=Field::Workspace as usize).map(|_| Default::default()).collect())
    }
}
impl std::ops::Deref for FormLines {
    type Target = [settings_line::Line];
    fn deref(&self) -> &Self::Target { &self.0 }
}
impl std::ops::DerefMut for FormLines {
    fn deref_mut(&mut self) -> &mut Self::Target { &mut self.0 }
}

#[derive(Default)]
pub(super) struct State {
    naming_draft: String,
    commands: agent_commands::Page,
    hosts: HostPage,
    local: local::Page,
    hosts_changed: bool,
    connection: local::Connection,
    connection_epoch: u64,
    report_revision: u64,
    config_revision: u64,
    suspended_input: bool,
    pub(super) permissions: Option<gpui::Entity<permissions::Monitor>>,
    options: Options,
    routes: routes::Routes,
    editor: Option<host_editor::Editor>,
    closing_editor: Option<host_editor::Editor>,
    pub(super) report: Option<Report>,
    loading: bool,
    // Only a foreground read belongs to the page. Writes must finish even
    // when the user navigates away before their acknowledgement arrives.
    loading_read: bool,
    install_requested: bool,
    installing_agents: Option<Instant>,
    agent_error: Option<String>,
    #[cfg(feature = "visual-tests")]
    fixture_agent_failure: bool,
    pub(super) loaded: Option<Instant>,
    error: Option<String>,
    manual: bool,
    bot_write: Option<(BotWrite, Instant)>,
    bot_error: Option<String>,
    owner_label: server_bot::OwnerLabel,
    oauth: oauth::Panel,
    reveal_bot_end: std::rc::Rc<std::cell::Cell<bool>>,
    revoke_error: Option<String>,
    transition: Option<(Instant, f32)>,
    progress: f32,
    domain: String,
    app_id: String,
    secret: String,
    reveal_draft: bool,
    copied_permissions: Option<Instant>,
    reconfigure: bool,
    change_started: Option<(Instant, f32)>,
    change_progress: f32,
    change_height: integrations::DisclosureHeight,
    manual_height: integrations::DisclosureHeight,
    web_panel: web_shell::WebPanel,
    web_change: Option<Instant>,
    web_revision: u64,
    #[cfg(feature = "visual-tests")]
    fixture_web_failure: bool,
    web_commands: web_commands::State,
    scan: Scan,
    scan_epoch: u64,
    scan_lark: Option<bool>,
    scan_request: bool,
    generation: u64,
    focus: Option<Field>,
    // Independent selections, composition, layout and undo for each single-line field.
    form_lines: FormLines,
    task_scroll: gpui::ScrollHandle,
    task_indicator: schedules::scroll::Indicator,
    task_transition: Option<(Instant, f32)>,
    task_progress: f32,
    reveal_field: std::cell::Cell<Option<Field>>,
    closing_task: Option<TaskDraft>,
    task_menu: Option<schedules::Menu>,
    task_preview: Option<schedules::Preview>,
    task_error_selection: Option<schedules::ErrorSelection>,
    draft: Option<TaskDraft>,
    dialog: Option<schedules::Dialog>,
    defaults: Option<Defaults>,
    saved_defaults: Option<Defaults>,
    defaults_error: Option<String>,
    #[cfg(all(windows, feature="visual-tests"))]
    default_buttons: [std::rc::Rc<std::cell::Cell<gpui::Bounds<gpui::Pixels>>>; 2],
    #[cfg(all(windows, feature="visual-tests"))]
    task_agent_button: std::rc::Rc<std::cell::Cell<gpui::Bounds<gpui::Pixels>>>,
    calendar_check: Option<Instant>,
    calendar_error: Option<String>,
    pub(super) scroll: gpui::ScrollHandle,
}
#[derive(Default)]
enum Scan {
    #[default]
    Idle,
    Starting(Instant),
    Showing(Registration),
    Failed,
}
impl Scan {
    fn active(&self) -> bool {
        matches!(self, Self::Starting(_) | Self::Showing(_))
    }
}
struct Registration {
    id: String,
    url: String,
    seconds: u64,
}
enum ResultData {
    Command(Value),
    Config(Box<local::Settings>),
    Local(Box<local::Snapshot>),
    Saved(Box<local::Settings>),
    Hosts(Box<crate::host_settings::HostSettings>),
    Mesh(crate::host_settings::Mesh),
    Updated(Report, String),
    Revoked(Collaborators),
    Calendars(Value, Option<Value>),
    Web(Web, Option<String>),
    Show(Registration),
    Pending(u64, bool),
    Chats(Vec<Chat>),
    Permissions(Audit),
    Preview(Result<String, String>),
}
// ServerSettingsView targets the relay section from Feishu and Web Shell.
// TerminalServerSettingsHosting opens the host list for Web Shell only.
#[derive(Clone, Copy)]
enum ServiceLink {
    Feishu,
    Schedules,
    FeishuRelay,
    WebRelay,
}

impl ServiceLink {
    fn route(self, standalone: bool) -> (SettingsTab, Option<&'static str>) {
        match self {
            Self::Feishu => (SettingsTab::Integrations, Some("feishu-bridge")),
            Self::Schedules => (SettingsTab::Schedules, None),
            Self::WebRelay if !standalone => (SettingsTab::RemoteHosts, None),
            Self::WebRelay | Self::FeishuRelay => (SettingsTab::RemoteHosts, Some("remote-hosts-relay")),
        }
    }
}

#[derive(Clone)]
enum Action {
    Command(agent_commands::Edit),
    Local(local::Edit),
    Bot(EditBot),
    OAuth(oauth::Command),
    Revoke(grants::Revoke),
    Host(HostAction),
    Retry,
    ToggleAgents(bool),
    Naming(bool),
    ResetTemplate,
    ClearNaming(bool),
    Web(bool),
    Rotate,
    Reveal,
    Qr,
    Copy,
    Open(String),
    Manual,
    Reconfigure,
    ForgetOwner(String),
    CopyPermissions,
    Connect,
    Register,
    CancelScan,
    Cancel,
    Patch(Value),
    Go(ServiceLink),
    Focus(Field),
    Edit(String),
    Runs(String),
    Delete(String),
    ConfirmDelete,
    Task(&'static str, String),
    ScriptEnabled,
    Silent,
    Missed,
    SaveTask,
    DefaultsReset,
    DefaultsApply,
    CalendarCheck,
    Dedicated,
}
impl State {
    // Ignore late begin/poll results and timers without cancelling unrelated
    // settings lookups or discarding the manual editor.
    fn cancel_scan(&mut self) {
        self.scan_epoch = self.scan_epoch.wrapping_add(1);
        self.scan_lark = None;
        self.scan = Scan::Idle;
        self.options.grant = false;
        if std::mem::take(&mut self.scan_request) {
            self.loading = false;
        }
    }

    fn toggle_change(&mut self) {
        self.bot_error = None;
        self.change_started = Some((Instant::now(), self.change_progress));
        self.reconfigure = !self.reconfigure;
        if self.reconfigure {
            self.reveal_bot_end.set(true);
        } else if !self.options.grant {
            self.cancel_scan();
        }
        self.manual = false;
        self.transition = None;
        self.progress = 0.;
        self.sync_bot_draft();
    }

    fn begin_scan(&mut self) {
        self.scan_epoch = self.scan_epoch.wrapping_add(1);
        self.scan_lark = None;
        self.scan = Scan::Starting(Instant::now());
        if !self.options.grant {
            self.reveal_bot_end.set(true);
        }
    }

    fn clear_bot_secret(&mut self) {
        self.secret.clear();
        self.form_lines[Field::Secret as usize] = Default::default();
        self.reveal_draft = false;
        self.copied_permissions = None;
    }

    fn can_connect(&self) -> bool {
        self.manual && !self.loading && !self.app_id.trim().is_empty() && !self.secret.trim().is_empty()
    }

    fn sync_bot_draft(&mut self) {
        let configured = self.bot().filter(|b| b.availability != Availability::Unconfigured);
        let (domain, id) = configured.map(|b| (b.domain.clone(), b.app_id.clone()))
            .unwrap_or_else(|| ("feishu".into(), String::new()));
        self.domain = domain;
        self.app_id = id;
        self.form_lines[Field::AppId as usize].start_edit(&self.app_id);
        self.clear_bot_secret();
    }

    // A refresh of a different settings page may still be in flight when
    // the palette requests installation. Only dispatch once the form is ready.
    pub(super) fn request_agent_install(&mut self) {
        if self.installing_agents.is_none() {
            self.install_requested = true;
        }
    }
    fn agent_progress(&self) -> Option<Instant> {
        // A pending initial read has the same indicator as installation,
        // but must not consume an install requested by the command palette.
        static START: std::sync::LazyLock<Instant> = std::sync::LazyLock::new(Instant::now);
        self.installing_agents.or_else(|| (self.loading && self.report.is_none()).then(|| *START))
    }

    fn take_agent_install(&mut self) -> bool {
        // A palette command can open this page before server.version arrives.
        // Wait for that connection's report and discard unavailable requests.
        if self.loading || self.report.is_none() && self.error.is_none() {
            return false;
        }
        std::mem::take(&mut self.install_requested)
            && self.allows_action(&Action::ToggleAgents(true))
    }
    fn start_page_request(&mut self, read: bool) {
        self.loading = true;
        self.loading_read = read;
        self.error = None;
    }

    fn accepts_reply(&self, generation: u64, epoch: u64, page_read: bool) -> bool {
        epoch == self.connection_epoch && (!page_read || generation == self.generation)
    }

    fn read_revision(&self, method: &str) -> u64 {
        if method == "server.get_config" { self.config_revision } else { self.report_revision }
    }

    fn finish_page_request(&mut self, generation: u64) -> bool {
        self.loading = false;
        self.loading_read = false;
        if generation != self.generation {
            self.loaded = None;
            return false;
        }
        true
    }

    pub(super) fn close_window(&mut self, connected: bool) {
        self.leave();
        // Only reuse rows from a live workspace connection. Temporary pipes
        // may open against a different server on the next visit.
        if !connected || self.web_change.is_some() {
            self.report = None;
        } else {
            self.clear_cached_link();
        }
    }

    fn clear_cached_link(&mut self) {
        if let Some(web) = self.report.as_mut().and_then(|r| r.web.as_mut().ok()) {
            // Never retain a working sign-in link for the next first frame.
            web.url = None;
            web.display_url = None;
        }
    }

    pub(super) fn leave(&mut self) {
        self.commands.leave();
        self.leave_read();
        if std::mem::take(&mut self.loading_read) {
            self.loading = false;
        }
        // Retain the last rendered rows while re-reading external hook
        // changes and page-specific details on the next visit.
        self.loaded = None;
        self.suspended_input = false;
        self.install_requested = false;
        self.agent_error = None;
        self.hosts = HostPage::default();
        self.local = Default::default();
        self.permissions = None;
        self.hosts_changed = false;
        self.options = Default::default();
        self.routes = Default::default();
        self.form_lines = Default::default();
        self.editor = None;
        self.closing_editor = None;
        self.focus = None;
        self.task_scroll = Default::default();
        self.task_indicator = Default::default();
        self.task_transition = None;
        self.task_progress = 0.;
        self.reveal_field.set(None);
        self.error = None;
        self.cancel_scan();
        self.generation += 1;
        self.clear_bot_secret();
        self.app_id.clear();
        self.domain.clear();
        self.bot_write = None;
        self.revoke_error = None;
        self.bot_error = None;
        self.manual = false;
        self.transition = None;
        self.progress = 0.;
        self.reconfigure = false;
        self.change_started = None;
        self.change_progress = 0.;
        self.change_height = Default::default();
        self.manual_height = Default::default();
        self.web_panel = Default::default();
        self.owner_label = Default::default();
        self.oauth = Default::default();
        self.reveal_bot_end = Default::default();
        self.draft = None;
        self.closing_task = None;
        self.task_preview = None;
        self.task_error_selection = None;
        self.task_menu = None;
        self.dialog = None;
        self.defaults = None;
        self.saved_defaults = None;
        self.defaults_error = None;
        self.calendar_check = None;
        self.calendar_error = None;
        self.scroll = gpui::ScrollHandle::new();
    }
    pub(super) fn active_line(&mut self) -> Option<(&mut settings_line::Line, &mut String, bool)> {
        if self.unavailable() {
            return None;
        }
        if let Some(editor) = &mut self.editor {
            return editor.line(self.focus?);
        }
        use Field::*;
        let key = self.focus?;
        let value = match key {
            HostAddress | HostName | HostToken => return None,
            RelayAddress | RelayToken | RelayName => return self.hosts.relay_line(key),
            TabTemplate => &mut self.naming_draft,
            CommandText => &mut self.commands.draft_mut()?.command,
            CommandName => &mut self.commands.draft_mut()?.name,
            CommandFolder => &mut self.commands.draft_mut()?.folder,
            Port => &mut self.local.port,
            NodeName => &mut self.local.name,
            ChatId => &mut self.options.target,
            Footer => &mut self.options.footer,
            Refresh => &mut self.options.refresh,
            AppId => &mut self.app_id,
            Secret => &mut self.secret,
            RouteFilter => &mut self.routes.query,
            Name => &mut self.draft.as_mut()?.name,
            Prompt => &mut self.draft.as_mut()?.prompt,
            Script => &mut self.draft.as_mut()?.script,
            TaskIdle => &mut self.draft.as_mut()?.task_idle,
            Cwd => &mut self.draft.as_mut()?.cwd,
            Cron => &mut self.draft.as_mut()?.cron,
            Zone => &mut self.draft.as_mut()?.zone,
            Minutes => &mut self.draft.as_mut()?.minutes,
            At => &mut self.draft.as_mut()?.at,
            Target => &mut self.draft.as_mut()?.target,
            Model => &mut self.draft.as_mut()?.model,
            Effort => &mut self.draft.as_mut()?.effort,
            Title => &mut self.draft.as_mut()?.title,
            DefaultTarget => &mut self.defaults.as_mut()?.target,
            DefaultTitle => &mut self.defaults.as_mut()?.title,
            DefaultZone => &mut self.defaults.as_mut()?.zone,
            Idle => &mut self.defaults.as_mut()?.idle,
            Limit => &mut self.defaults.as_mut()?.limit,
            Threshold => &mut self.defaults.as_mut()?.threshold,
            Workspace => &mut self.defaults.as_mut()?.workspace,
        };
        let line = &mut self.form_lines[key as usize];
        if matches!(key, Prompt | Script) {
            line.enable_multiline();
        }
        Some((line, value, key == Secret))
    }
    fn blur_line(&mut self) {
        if let Some((line, _, _)) = self.active_line() {
            line.blur();
        }
        self.settle_local_input();
        self.hosts.settle_input();
    }
    // A save serializes writes, not input. The server form remains usable
    // while its previous patch is in flight, including keyboard focus.
    fn allows_action(&self, action: &Action) -> bool {
        match action {
            Action::Command(action) => self.command_enabled(action),
            Action::Focus(Field::CommandText | Field::CommandName | Field::CommandFolder) =>
                self.commands.editable() && !self.unavailable(),
            Action::ToggleAgents(_) | Action::Naming(_) => !self.loading && !self.unavailable()
                && self.report.as_ref().is_some_and(|r| r.agent_launch && r.agents.is_ok()),
            Action::Register => !self.loading && !self.scan.active()
                && self.report.as_ref().is_some_and(|report| report.features.registration),
            Action::Bot(EditBot::Grant | EditBot::Audit) => !self.loading && !self.options.audit_loading && !self.options.grant,
            Action::OAuth(command) => self.enabled_bot().is_some() && self.oauth.allows(*command),
            Action::ForgetOwner(owner) => !self.loading && !owner.is_empty()
                && self.enabled_bot().is_some_and(|bot| &bot.owner == owner),
            Action::Revoke(target) => !self.loading && self.can_revoke(target),
            Action::Web(_) | Action::Rotate => self.can_change_web(),
            Action::Copy | Action::Qr | Action::Reveal => {
                !self.unavailable() && self.web().is_some_and(|web| web.enabled && web.url.is_some())
            }
            // The body remains painted while a disclosure is closing.
            Action::Focus(Field::AppId | Field::Secret) | Action::CopyPermissions | Action::Connect =>
                self.manual && !self.loading,
            Action::Focus(Field::ChatId | Field::Footer | Field::Refresh)
            | Action::Bot(EditBot::Menu | EditBot::ApplyTarget | EditBot::ApplyFooter | EditBot::Test) =>
                self.options.expanded && !self.loading,
            Action::Focus(Field::TabTemplate) | Action::ClearNaming(_) | Action::ResetTemplate =>
                !self.unavailable() && self.report.as_ref().is_none_or(|r| r.agent_launch),
            Action::Focus(key @ (Field::Port | Field::NodeName)) => {
                !self.unavailable() && self.local.report.as_ref()
                    .is_some_and(|report| report.fields().contains(key))
            }
            Action::Local(edit) => !self.unavailable() && self.local.allows(*edit, self.loading),
            Action::Focus(key @ (Field::RelayAddress | Field::RelayToken | Field::RelayName)) => {
                !self.unavailable() && (!self.loading || self.hosts.writing_config())
                    && self.hosts.editable(*key)
            }
            Action::Host(target @ (HostAction::Lan(_) | HostAction::RevealLink(_) | HostAction::Copy(..))) => {
                !self.unavailable() && self.hosts.current_pairing_action(target)
                    && (!self.loading || !matches!(target, HostAction::Lan(_)))
            }
            Action::Host(HostAction::Apply) => {
                !self.unavailable() && !self.loading && self.hosts.applying.is_none() && self.hosts.dirty()
            }
            Action::Host(HostAction::Deploy) => !self.unavailable(),
            Action::Host(command @ (HostAction::Revert | HostAction::Toggle | HostAction::RevealToken(_))) => {
                !self.unavailable() && (!self.loading || self.hosts.writing_config())
                    && match command {
                        HostAction::Toggle => self.hosts.editable(Field::RelayAddress),
                        HostAction::RevealToken(target) => self.hosts.can_reveal_relay_token(*target),
                        _ => self.hosts.report.is_some(),
                    }
            }
            Action::Cancel | Action::CancelScan | Action::Go(_) | Action::Open(_) => true,
            _ => !self.loading,
        }
    }
    fn previous_address(&self) -> Option<String> {
        self.editor
            .as_ref()
            .filter(|_| self.focus == Some(Field::HostAddress))
            .map(|e| e.address.clone())
    }
    fn line_edited(&mut self, old: Option<String>, paste: bool) {
        if let Some(field @ (Field::CommandText | Field::CommandName | Field::CommandFolder)) = self.focus {
            self.command_edited(field);
            return;
        }
        if let Some(editor) = &mut self.editor {
            editor.error = None;
            if self.focus == Some(Field::HostToken) {
                editor.edited_token();
            }
            if let Some(old) = old {
                editor.address_changed(&old, paste);
            }
        } else if let Some(key) = self.focus {
            if self.draft.is_some() {
                self.error = None;
                self.task_error_selection = None;
            }
            if key as usize >= Field::DefaultTarget as usize {
                self.defaults_error = None;
            }
            if matches!(key, Field::Port | Field::NodeName) {
                self.local.edited(key);
            }
            if key == Field::RouteFilter { self.routes.reset_scroll(); }
            self.options.edited(key);
            if matches!(key, Field::RelayAddress | Field::RelayToken | Field::RelayName) {
                self.hosts.edited(key);
            }
        }
    }
    pub(super) fn commit_line(
        &mut self,
        range: Option<std::ops::Range<usize>>,
        text: &str,
    ) -> bool {
        let old = self.previous_address();
        let Some((line, value, secret)) = self.active_line() else {
            return false;
        };
        if text.is_empty() && range.is_none() {
            line.blur();
            return true;
        }
        line.commit(value, range, text, secret);
        self.line_edited(old, text.chars().count() > 1);
        true
    }
    // A temporary switch away from the settings window ends composition
    // and mouse capture, but the sheet still owns its first responder.
    pub(super) fn deactivate(&mut self) {
        let resume = if self.commands.visible() || self.draft.is_some() || self.editor.is_some() { self.focus } else { None };
        self.blur();
        self.focus = resume;
    }
    pub(super) fn blur(&mut self) {
        self.blur_line();
        self.reveal_draft = false;
        self.commands.menu = None;
        self.hosts.blur_fields();
        self.hosts.hide_secrets();
        self.local.hide_text();
        self.options.menu = None;
        self.routes.dismiss_menu();
        if let Some(e) = &mut self.editor {
            e.blur_lines();
            e.menu = None;
            e.reveal = false
        }
        self.focus = None;
        self.task_indicator.cancel();
        self.reveal_field.set(None);
        self.task_menu = None;
        self.owner_label.clear();
        self.oauth.deselect();
        self.web_panel.hide(&self.scroll);
    }
    pub(super) fn animate_host_editor(&mut self, window: &Window, motion: Motion) {
        if let Some(editor) = self.editor.as_mut().or(self.closing_editor.as_mut()) {
            let animate = motion != Motion::Off && !crate::config::reduce_motion();
            editor.route_inactive = !window.is_window_active();
            if editor.advance(Instant::now(), animate) {
                window.request_animation_frame();
            } else {
                self.closing_editor = None;
            }
        }
    }

    pub(super) fn animate(&mut self, window: &Window, motion: Motion, cx: &mut Context<FugueWorkspace>) {
        self.hosts.animate(window, motion);
        self.options.animate(window, motion, &self.reveal_bot_end);
        self.animate_host_editor(window, motion);
        let now = Instant::now();
        let animate = motion != Motion::Off && !crate::config::reduce_motion();
        self.animate_dialog(window, now, animate, cx);
        if self.task_menu.as_ref().is_some_and(schedules::Menu::cancelled) {
            self.task_menu = None;
        }
        if self.draft.is_some() && self.task_menu.is_none() {
            self.task_indicator.advance(&self.task_scroll, window, now, animate, cx);
        } else {
            self.task_indicator = Default::default();
        }
        self.commands.animate(window, now, animate);
        self.routes.animate(window, now, animate);
        let changing = integrations::disclosure(&mut self.change_started,
            &mut self.change_progress, self.reconfigure, 160, now, animate);
        let editing = integrations::disclosure(&mut self.transition,
            &mut self.progress, self.manual, if self.reconfigure { 150 } else { 160 }, now, animate);
        let sheet = integrations::disclosure(&mut self.task_transition,
            &mut self.task_progress, self.draft.is_some(), 160, now, animate);
        if self.task_progress == 0. && self.draft.is_none() {
            self.closing_task = None;
        }
        if changing || editing || sheet || (self.draft.is_some() && self.reveal_field.get().is_some()) {
            window.request_animation_frame();
        }
        if self.manual && editing || self.reconfigure && changing {
            self.reveal_bot_end.set(true);
        }
    }
    // Some headings exist in a loading placeholder, before the controls
    // below them give the scroll view its final height. Only consume a
    // request when we have the page data needed to resolve its destination.
    pub(super) fn scroll_target(&self, page: SettingsTab, requested: &'static str) -> Option<&'static str> {
        if self.unavailable() || self.loading_read {
            return None;
        }
        let destination = match page {
            SettingsTab::Server => return self.local.scroll_target(requested),
            SettingsTab::RemoteHosts if self.hosts.report.is_none() && self.error.is_none() => return None,
            SettingsTab::Integrations => {
                let report = self.report.as_ref()?;
                match requested {
                    "session-naming" | "session-clear-tab-naming"
                        if !report.agent_launch => "coding-agents",
                    "session-naming" if !report.agents.as_ref().is_ok_and(|a| a.enabled()) => "coding-agents",
                    "feishu-target-chat-id" | "feishu-card-footer-extension"
                        if !self.bot().is_some_and(|b| b.availability == Availability::Enabled)
                            || !self.options.expanded => "feishu-bridge",
                    _ => requested,
                }
            }
            SettingsTab::Schedules => {
                let report = self.report.as_ref()?;
                if requested == "feishu-schedule-defaults"
                    && (!report.features.schedules || self.defaults.is_none() || report.schedule.is_err()
                        || !self.bot().is_some_and(|b| b.availability == Availability::Enabled))
                {
                    "feishu-scheduled-tasks"
                } else {
                    requested
                }
            }
            _ => requested,
        };
        Some(destination)
    }

    pub(super) fn can_return_to_session(&self) -> bool {
        // The just-saved editor may still be fading out.
        self.editor.is_none() && !self.hosts.confirming_removal() && !self.hosts.menu_open()
    }

    pub(super) fn restoring_editor(&self) -> bool {
        self.suspended_input || self.has_sheet()
    }

    pub(super) fn has_sheet(&self) -> bool {
        self.commands.visible() || self.routes.visible() || self.hosts.confirming_removal() || self.editor.is_some() || self.closing_editor.is_some() || self.dialog.is_some()
            || self.draft.is_some() || self.closing_task.is_some()
    }

    // Without an active text field the platform input handler normally starts
    // a sidebar search. Never do that for a menu, modal or outgoing sheet.
    pub(super) fn suspends_implicit_search(&self, search_focused: bool) -> bool {
        self.unavailable() && self.suspended_input && !search_focused
    }

    pub(super) fn blocks_text_input(&self) -> bool {
        !self.unavailable() && (self.commands.menu.is_some() || self.routes.blocks_input() || self.hosts.selecting() || self.hosts.menu_open() || self.task_menu.is_some()
            || self.editor.as_ref().is_some_and(|e| e.menu.is_some())
            || self.has_sheet() && (self.focus.is_none() || self.closing_editor.is_some()
                || self.closing_task.is_some() || self.dialog.is_some()))
    }

    pub(super) fn can_navigate_externally(&self, language: Language) -> bool {
        !self.has_sheet() && !self.scan.active() && !self.manual && !self.reconfigure
            && !self.local.has_draft() && !self.hosts.dirty() && self.focus.is_none()
            && !self.options.has_draft(self.bot())
            && !self.defaults.as_ref().zip(self.bot()).is_some_and(|(draft, bot)| {
                draft.dirty(&Defaults::read(&bot.schedule, language), language)
            })
    }
    pub(super) fn has_input(&self) -> bool {
        !self.unavailable() && self.focus.is_some()
    }
    fn dismiss_task(&mut self) {
        self.task_menu = None;
        if let Some(draft) = self.draft.take() {
            self.closing_task = Some(draft);
            self.task_transition = Some((Instant::now(), self.task_progress));
        }
    }
    fn reset_scroll(&mut self) {
        self.scroll.set_offset(gpui::point(px(0.), px(0.)));
    }
    pub(super) fn insert(&mut self, text: &str) {
        self.commit_line(None, text);
    }
    fn bot(&self) -> Option<&Bot> {
        self.report.as_ref()?.bot.as_ref().ok()
    }
    pub(super) fn web(&self) -> Option<&Web> {
        self.report.as_ref()?.web.as_ref().ok()
    }
    fn reset_defaults(&mut self, language: Language) {
        self.defaults_error = None;
        for line in &mut self.form_lines[Field::DefaultTarget as usize..] {
            *line = Default::default();
        }
        self.defaults = self.bot().map(|b| Defaults::read(&b.schedule,language));
        self.saved_defaults.clone_from(&self.defaults);
    }

    fn accept_report(&mut self, report: Report, revision: u64, web_revision: u64) {
        // A write can emit its own notification. Keep the acknowledgement,
        // but don't delay the pending refresh for the entire poll interval.
        self.loaded = (revision == self.report_revision).then(Instant::now);
        self.merge_report(report, web_revision);
    }

    fn sync_defaults(&mut self, language: Language, applied: bool) {
        let Some(bot) = self.bot() else { return };
        if applied || self.defaults.is_none() || self.saved_defaults.is_none() {
            self.reset_defaults(language);
            return;
        }
        // Apply writes a whole schedule patch. Refresh untouched fields even
        // when another field is dirty, so a save cannot undo an external edit.
        let next = Defaults::read(&bot.schedule, language);
        let old = self.saved_defaults.replace(next.clone()).unwrap();
        if old == next { return; }
        let draft = self.defaults.as_mut().unwrap();
        if (draft.group, &draft.target) == (old.group, &old.target)
            && self.focus != Some(Field::DefaultTarget)
            && (old.group, &old.target) != (next.group, &next.target)
        {
            draft.group = next.group;
            draft.target = next.target;
            self.form_lines[Field::DefaultTarget as usize] = Default::default();
        }
        if draft.dedicated == old.dedicated {
            draft.dedicated = next.dedicated;
        }
        for (key, value, previous, saved) in [
            (Field::DefaultTitle, &mut draft.title, old.title, next.title),
            (Field::DefaultZone, &mut draft.zone, old.zone, next.zone),
            (Field::Idle, &mut draft.idle, old.idle, next.idle),
            (Field::Limit, &mut draft.limit, old.limit, next.limit),
            (Field::Threshold, &mut draft.threshold, old.threshold, next.threshold),
            (Field::Workspace, &mut draft.workspace, old.workspace, next.workspace),
        ] {
            if *value == previous && previous != saved && self.focus != Some(key) {
                *value = saved;
                self.form_lines[key as usize] = Default::default();
            }
        }
    }

    fn next_field(&mut self, back: bool) {
        use Field::*;
        let fields = if let Some(editor) = &self.editor {
            editor.fields()
        } else if let Some(report) = &self.local.report {
            let fields = report.fields();
            if fields.is_empty() { self.blur(); return; }
            fields
        } else if let Some(config) = &self.hosts.report {
            if self.unavailable() || self.loading && !self.hosts.writing_config() {
                return;
            }
            let editable: Vec<_> = [
                (RelayAddress, "relay_url"),
                (RelayToken, "relay_auth_token"),
                (RelayName, "node_name"),
            ]
            .into_iter()
            .filter_map(|(field, name)| (!config.locked(name)).then_some(field))
            .collect();
            if editable.is_empty() {
                self.blur();
                return;
            }
            editable
        } else if let Some(d) = &self.draft {
            let mut v = vec![Name];
            if !d.notify {
                v.extend([Model, Effort, Cwd]);
            }
            match d.trigger {
                Trigger::Cron => v.extend([Cron, Zone]),
                Trigger::Interval => v.push(Minutes),
                Trigger::Once => v.push(At),
            }
            if d.target_mode == DeliveryTarget::Group { v.push(Target); }
            v.extend([Title, Prompt, Script]);
            if !d.notify {
                v.push(TaskIdle);
            }
            v
        } else if matches!(self.focus, Some(ChatId | Footer | Refresh)) {
            vec![ChatId, Footer, Refresh]
        } else if self.manual {
            vec![AppId, Secret]
        } else {
            let mut v = vec![DefaultTitle, DefaultZone, Idle, Limit, Threshold, Workspace];
            if self.defaults.as_ref().is_some_and(|d| d.group) {
                v.insert(0, DefaultTarget)
            }
            v
        };
        let len = fields.len();
        let next = match fields.iter().position(|f| Some(*f) == self.focus) {
            Some(i) if back => (i + len - 1) % len,
            Some(i) => (i + 1) % len,
            None if back => len - 1,
            None => 0,
        };
        self.blur_line();
        self.focus = Some(fields[next]);
        self.hosts.blur_fields();
        if let Some(e) = &mut self.editor {
            e.blur_lines();
        }
        if let Some((line, s, _)) = self.active_line() {
            line.focus(s, true);
        }
        if self.draft.is_some() {
            self.reveal_field.set(self.focus);
        }
    }
}
fn ok_url(url: &str) -> bool {
    url::Url::parse(url).is_ok_and(|u| matches!(u.scheme(), "http" | "https") && u.host().is_some())
}
impl FugueWorkspace {
    pub(super) fn load_settings_if_needed(&mut self, cx: &mut Context<Self>) {
        if self.services.reading_settings() {
            // Restore the visible form before re-enabling a suspended editor.
            // A focused field normally suppresses polling, but not this read.
            match self.settings_page {
                SettingsTab::Server | SettingsTab::RemoteHosts =>
                    self.server_request("server.get_config", json!({}), cx),
                SettingsTab::Integrations | SettingsTab::AgentCommands | SettingsTab::Schedules =>
                    self.server_request("", Value::Null, cx),
                _ => {}
            }
            return;
        }
        if self.services.unavailable() { return; }
        if self.settings_page == SettingsTab::Integrations {
            self.reconcile_web_text();
            self.load_oauth(cx);
            if !self.search.server_only {
                self.load_routes(cx);
            }
        }
        if self.settings_page == SettingsTab::Server {
            self.services.settle_local_input();
            // The settings page may be using a temporary pipe while there
            // is no workspace client. Monitor can reconnect independently.
            // Isolated development fixtures never open a production pipe.
            let isolated = cfg!(debug_assertions) && std::env::var_os("FUGUE_GPUI_DEV_DIR").is_some();
            if self.services.permissions.is_none() && (self.local_server.is_some()
                || !isolated || self.permission_source.as_ref().and_then(|p| p.upgrade()).is_some())
            {
                self.services.permissions = Some(self.permission_monitor(cx));
            }
            let s = &self.services;
            if !s.loading && !s.local.refreshing && s.error.is_none() && s.local.due() {
                self.server_request("server.get_config",json!({}),cx);
            }
            return;
        }
        if self.settings_page == SettingsTab::Integrations && self.services.take_agent_install() {
            self.service_action(Action::ToggleAgents(true), cx);
            return;
        }
        if self.settings_page == SettingsTab::RemoteHosts {
            self.services.hosts.settle_input();
            self.services.hosts.reconcile(&self.remote_hosts);
            self.reconcile_host_text(host_editor::Surface::Settings);
            let s = &self.services;
            if !s.loading && s.error.is_none() && (s.hosts.loaded.is_none() || (s.hosts_changed && s.editor.is_none())) {
                self.services.hosts_changed = false;
                self.server_request("server.get_config", json!({}), cx)
            }
            return;
        }
        if self.settings_page == SettingsTab::AgentCommands {
            let s = &self.services;
            if !s.loading && !s.commands.visible() && s.error.is_none()
                && s.loaded.is_none_or(|t| t.elapsed() >= Duration::from_secs(60)) {
                self.server_request("", Value::Null, cx);
            }
            return;
        }
        if !matches!(
            self.settings_page,
            SettingsTab::Integrations | SettingsTab::Schedules
        ) {
            return;
        }
        if self.settings_page == SettingsTab::Schedules && self.services.defaults.is_none() {
            self.services.reset_defaults(self.prefs.language);
        }
        let s = &self.services;
        if s.dialog.is_some() || s.calendar_check.is_some() {return}
        if matches!(self.settings_page,SettingsTab::Integrations|SettingsTab::Schedules)
            && !s.loading
            && s.error.is_none()
            && !s.scan.active()
        {
            if let Some(b) = s.bot().filter(|b| b.availability == Availability::Enabled) {
                if b.app_id != s.options.app_id {
                    self.services.sync_options();
                }
                if self.settings_page == SettingsTab::Integrations && self.supports_bot_permissions()
                    && self.services.options.audit.is_none() {
                    self.server_request("feishu.permissions.audit", json!({}), cx);
                }
                if !self.services.options.chats_loaded {
                    self.server_request("feishu.cli", feishu::chats_params(), cx);
                }
            }
        }
        let s = &self.services;
        if !s.loading
            && !s.scan.active()
            && s.draft.is_none()
            && s.focus.is_none()
            && s.error.is_none()
            && s.loaded
                .is_none_or(|t| t.elapsed() >= Duration::from_secs(60))
        {
            self.server_request("", Value::Null, cx);
        }
    }
    fn server_request(&mut self, method: &'static str, params: Value, cx: &mut Context<Self>) {
        let s = &mut self.services;
        let page_read = matches!(method, "" | "server.get_config");
        let restoring = s.reading_settings() && page_read;
        let web_change = matches!(method, "webshell.set_enabled" | "webshell.rotate");
        let busy = if web_change { !s.can_change_web() } else { s.loading };
        if busy || (s.unavailable() && !restoring) {
            return;
        }
        let local_page = self.settings_page == SettingsTab::Server && matches!(method, "server.get_config" | "server.set_config");
        if cfg!(debug_assertions) && std::env::var_os("FUGUE_GPUI_DEV_DIR").is_some() && local_page {
            s.local.fixture(method,params);
            s.finish_read(None);
            return;
        }
        #[cfg(not(feature = "visual-tests"))]
        if self.search.server_only && cfg!(debug_assertions) && std::env::var_os("FUGUE_GPUI_DEV_DIR").is_some()
            && crate::remote::dev_server_pipe().is_none() {
            s.error=Some(self.prefs.language.text("The local Fugue Server is offline.").into());
            s.finish_read(s.error.clone());
            return;
        }
        let bot_write = if method == "feishu.update_config" && self.settings_page == SettingsTab::Integrations {
            Some(s.begin_bot_write(&params["patch"]))
        } else {
            None
        };
        if web_change {
            s.begin_web_change();
        }
        #[cfg(feature = "visual-tests")]
        if std::env::var_os("FUGUE_GPUI_DEV_DIR").is_some() {
            if method.starts_with("agent.commands.") {
                s.fixture_command(method, params, self.prefs.language);
                cx.notify();
                return;
            }
            if method=="feishu.update_config" && self.settings_page == SettingsTab::Schedules {
                let patch=params["patch"]["schedule"].as_object().expect("schedule patch");
                let bot=s.report.as_mut().unwrap().bot.as_mut().unwrap();
                if !bot.schedule.is_object(){bot.schedule=json!({});}
                bot.schedule.as_object_mut().unwrap().extend(patch.clone());
                if patch.contains_key("default_target") {
                    assert!(!patch.contains_key("calendar_auto_update"));
                    s.reset_defaults(self.prefs.language);
                }
                cx.notify();
                return;
            }
            if method == "feishu.grants.revoke" {
                s.fixture_revoke(params);
                cx.notify();
                return;
            }
            if bot_write == Some(BotWrite::Settings) && self.search.server_only {
                s.fixture_server_bot_patch(&params["patch"]);
                cx.notify();
                return;
            }
            if let Some(write) = bot_write {
                assert_eq!(write, BotWrite::Connect);
                assert_eq!(params["patch"]["app_secret"], "dummy-fixture");
                // Hold the isolated response until the pending frame has been captured.
                s.loading = true;
                cx.notify();
                return;
            }
            if s.begin_agent_change(method) {
                let install = method == "agent.integrations.install";
                let naming = params.get("session_naming").and_then(Value::as_bool);
                assert!(install || naming.is_none());
                let start = s.installing_agents;
                let fail = std::mem::take(&mut s.fixture_agent_failure);
                s.loading = true;
                let generation = s.generation;
                cx.spawn(async move |weak, cx| {
                    let ms = if install && naming.is_none() { 1600 } else { 650 };
                    cx.background_executor().timer(Duration::from_millis(ms)).await;
                    let _ = weak.update(cx, |v, cx| {
                        let s = &mut v.services;
                        if s.installing_agents != start { return; }
                        s.loading = false;
                        s.installing_agents = None;
                        if generation != s.generation { return; }
                        if fail {
                            s.agent_error = Some("The existing hook could not be updated.".into());
                        } else {
                            let report = s.report.get_or_insert_with(Report::empty);
                            let h = &mut report.agents.as_mut().unwrap().harnesses[0];
                            h.session_naming = install && naming.unwrap_or(false);
                            h.items = if install {
                                vec![
                                    IntegrationItem { kind: "skill".into(), state: "current".into() },
                                    IntegrationItem { kind: "hook".into(), state: "current".into() },
                                ]
                            } else { Vec::new() };
                            s.loaded = Some(Instant::now());
                        }
                        cx.notify();
                    });
                }).detach();
                return;
            }
            if web_change {
                let rotated = method == "webshell.rotate";
                let enabled = rotated || params["enabled"] == true;
                let url = if rotated {
                    "https://example.invalid/w?token=rotated-fixture"
                } else {
                    "https://example.invalid/w?token=dummy-fixture"
                };
                let fail = std::mem::take(&mut s.fixture_web_failure);
                let generation = s.generation;
                let start = s.web_change;
                let reply = Web {
                    enabled: enabled && !fail,
                    url: (enabled && !fail).then(|| url.to_owned()),
                    via: Some("lan".into()),
                    ..Default::default()
                };
                cx.spawn(async move |weak, cx| {
                    cx.background_executor().timer(Duration::from_millis(850)).await;
                    let _ = weak.update(cx, |v, cx| {
                        let s = &mut v.services;
                        if s.web_change != start { return; }
                        let error = fail.then(|| "Web Shell could not be enabled.".to_owned());
                        s.finish_web_change(generation, rotated, Ok(ResultData::Web(reply, error)));
                        cx.notify();
                    });
                }).detach();
                return;
            }
            if method == "server.get_config" {
                let pairing = if self.search.server_only && self.search.target.get() == Some("remote-hosts-this-mac") {
                    json!({"via":"lan","url":"http://192.0.2.50:17777/mobile?token=fixture-token-only"})
                } else {
                    json!({"reason":"loopback_only","via":"none"})
                };
                let local = serde_json::from_value(json!({
                    "config":{"node_name":"DESKTOP-01"},
                    "effective":{"auth_token":"fixture-token-only"},
                    "mobile_pairing":pairing
                }))
                .unwrap();
                s.accept_hosts(local, false);
                s.hosts_changed = false;
                s.finish_read(None);
                return;
            }
            assert!(
                method.is_empty(),
                "A visual fixture must never modify server settings"
            );
            s.accept_report(Report::empty(), s.report_revision, s.web_revision);
            s.error = None;
            s.finish_read(None);
            s.sync_defaults(self.prefs.language, false);
            return;
        }
        // A periodic relay status read can take seconds during reconnect.
        // Keep the editor usable and discard stale reads after a save or page change.
        let checking = method == "feishu.schedule.cli";
        let applying_defaults = params.pointer("/patch/schedule/default_target").is_some();
        let hosts = !local_page && (method.starts_with("server.") || method.starts_with("mesh."));
        let local_read = !restoring && local_page && method == "server.get_config" && s.local.report.is_some();
        let local_request = s.local.begin(local_page, local_read, &params);
        let refreshing =
            !restoring && hosts && method == "server.get_config" && s.hosts.loaded.is_some() && s.error.is_none();
        let lan_write = hosts && method == "server.set_config" && params.get("allow_lan").is_some();
        let params_apply = hosts && method == "server.set_config" && !lan_write;
        if hosts {
            s.hosts.request += 1;
            if params_apply {
                s.hosts.begin_apply();
            } else if lan_write {
                s.hosts.begin_lan_update();
            }
        }
        let request = s.hosts.request;
        // Slow bot lookups should not disable the settings form.
        let lookup = match method {
            "feishu.permissions.audit" => Some(&mut s.options.audit_loading),
            "feishu.cli" => Some(&mut s.options.chats_loading),
            _ => None,
        };
        let lookup_app = if checking {
            if s.calendar_check.is_some() { return; }
            s.calendar_check = Some(Instant::now());
            s.calendar_error = None;
            Some(s.options.app_id.clone())
        } else if let Some(in_flight) = lookup {
            if *in_flight {
                return;
            }
            *in_flight = true;
            Some(s.options.app_id.clone())
        } else if web_change || refreshing || local_read {
            None
        } else {
            s.start_page_request(page_read);
            None
        };
        let web_revision = s.web_revision;
        let installing = s.begin_agent_change(method);
        let generation = s.generation;
        let connection_epoch = s.connection_epoch;
        let read_revision = s.read_revision(method);
        let client = self.local_server.clone().filter(|c| c.is_connected());
        let initial_open = client.is_none() && !refreshing && !local_read && page_read
            && (restoring || !method.is_empty() || s.report.is_none());
        let polling = method == "feishu.registration.poll" || method == "feishu.registration.begin";
        if method == "feishu.registration.begin" {
            s.begin_scan();
        }
        if polling {
            s.scan_request = true;
        }
        let scan_epoch = s.scan_epoch;
        let schedules_page = self.settings_page == SettingsTab::Schedules;
        cx.spawn(async move |view, cx| {
            let result = crate::remote::runtime()
                .spawn(async move {
                    let mut temporary = None;
                    let connection = if let Some(client) = client {
                        client
                    } else {
                        let (client, events) =
                            tokio::task::spawn_blocking(FugueClient::connect_local).await?
                                .map_err(|error| anyhow::Error::new(local::ConnectIssue::classify(&error)))?;
                        temporary = Some((client.clone(), events));
                        client
                    };
                    let mut data = if local_page {
                        // A temporary pipe is closed on return and cannot be
                        // reused for a follow-up read. Periodic reads also stay
                        // atomic so the existing status never flickers.
                        let config_first = temporary.is_none() && !local_read;
                        local::load(&connection, method, params, config_first).await
                    } else { server_update(&connection, method, params).await };
                    if let Ok(ResultData::Updated(report, _)) = &mut data {
                        if schedules_page && report.features.schedules && report.bot.as_ref().is_ok_and(|b| b.availability == Availability::Enabled) {
                            if let Ok(schedule) = &mut report.schedule {
                                let (calendars,tasks)=tokio::join!(
                                    connection.call_rpc_async("feishu.schedule.cli",json!({"subcommand":"schedule.calendars","args":{}})),
                                    connection.call_rpc_async("feishu.schedule.cli",json!({"subcommand":"schedule.list","args":{}}))
                                );
                                schedule.calendar_details(&calendars.unwrap_or_default(),&tasks.unwrap_or_default());
                            }
                        }
                    }
                    if temporary.is_some() {
                        connection.disconnect();
                    }
                    data
                })
                .await
                .map_err(anyhow::Error::from)
                .and_then(|r| r);
            let _ = view.update(cx, |this, cx| {
                let s = &mut this.services;
                // Navigation can start another read immediately. Ignore the
                // previous page before it can clear loading or change errors,
                // even when opening its temporary connection failed.
                if !s.accepts_reply(generation, connection_epoch, page_read) { return; }
                if local_read && local_request != s.local.request { return; }
                if refreshing && request != s.hosts.request { return; }
                // A change notification may arrive between the component RPCs
                // of a snapshot. Keep the old rows until a fresh read completes.
                // Writes still need their acknowledgement and error handling.
                if page_read && read_revision != s.read_revision(method) {
                    if local_read {
                        s.local.refreshing = false;
                    } else if !refreshing {
                        s.finish_page_request(generation);
                    }
                    cx.notify();
                    return;
                }
                let result = match result {
                    Err(error) if error.is::<local::ConnectIssue>() => {
                        let issue = *error.downcast_ref::<local::ConnectIssue>().unwrap();
                        if initial_open {
                            if generation == s.generation && (!hosts || request == s.hosts.request) {
                                s.temporary_open_failed(issue);
                                cx.notify();
                            }
                            return;
                        }
                        // Polls and failed writes leave the visible editor intact.
                        Err(anyhow::anyhow!("{}", this.prefs.language.text(issue.label())))
                    }
                    other => other,
                };
                if web_change {
                    s.finish_web_change(generation, method == "webshell.rotate", result);
                    cx.notify();
                    return;
                }
                if restoring {
                    if generation != s.generation || !s.reading_settings() { return; }
                    s.finish_read(result.as_ref().err().map(ToString::to_string));
                    if result.is_err() {
                        cx.notify();
                        return;
                    }
                    if hosts {
                        s.hosts_changed = false;
                    }
                } else if s.unavailable() {
                    return;
                }
                if local_page && generation == s.generation { s.local.refreshing = false; }
                if polling {
                    if scan_epoch != s.scan_epoch {
                        return;
                    }
                    s.scan_request = false;
                }
                if installing {
                    s.installing_agents = None;
                }
                if bot_write.is_some() {
                    s.bot_write = None;
                }
                if refreshing {
                    if s.editor.is_some() {
                        this.poll_host_status(cx);
                        return;
                    }
                }
                if checking && generation == s.generation {
                    s.calendar_check = None;
                    cx.notify();
                }
                if let Some(app) = lookup_app {
                    if generation != s.generation || s.options.app_id != app {
                        return;
                    }
                    if method == "feishu.cli" {
                        s.options.chats_loading = false;
                    } else if !checking {
                        s.options.audit_loading = false;
                    }
                } else if !local_read && !refreshing && !s.finish_page_request(generation) {
                    cx.notify();
                    return;
                }
                let mut poll = false;
                let mut test_footer = false;
                match result {
                    Ok(ResultData::Command(value)) => {
                        if let Some(patch) = s.command_reply(Ok(value), this.prefs.language) {
                            this.server_request("agent.commands.update", patch, cx);
                            cx.notify();
                            return;
                        }
                    }
                    Err(error) if method.starts_with("agent.commands.") => {
                        let _ = s.command_reply(Err(error.to_string()), this.prefs.language);
                    }
                    Ok(ResultData::Calendars(calendars,tasks)) => {
                        if let Some(schedule) = s.report.as_mut().and_then(|r| r.schedule.as_mut().ok()) {
                            schedule.update_calendars(&calendars, tasks.as_ref());
                        }
                    }
                    Err(error) if local_page && method == "server.set_config" => {
                        // Re-read the retained values without acknowledging a rejected draft.
                        s.local.rejected(error.to_string());
                        s.scroll.scroll_to_bottom();
                    }
                    Err(_) if lan_write => {
                        // Keep the error beside the action. A failed acknowledgement
                        // does not rule out a committed write, so read back once.
                        s.hosts.lan_rejected();
                        s.hosts_changed = true;
                    }
                    Err(error) if params_apply => {
                        s.hosts.rejected(error.to_string());
                        // A failed write may have been partially applied. Read
                        // back the configuration while keeping the user's edits.
                        s.hosts_changed = true;
                    }
                    Err(error) if refreshing => {
                        s.hosts.read_failed(error.to_string());
                        this.poll_host_status(cx);
                    }
                    Err(error) if local_read => {
                        s.local.refresh_failed(error.to_string());
                        this.poll_local(cx);
                    }
                    Err(error) if checking => s.calendar_error = Some(error.to_string()),
                    Err(error) if applying_defaults => s.defaults_error = Some(error.to_string()),
                    Ok(ResultData::Permissions(audit)) => s.options.accept_audit(audit),
                    Ok(ResultData::Chats(chats)) => {
                        s.options.chats_loaded = true;
                        s.options.chats = chats;
                    }
                    Ok(ResultData::Preview(result)) => s.options.preview = Some(result),
                    Err(error) if method == "feishu.cli" => {
                        s.options.chats_loaded = true;
                        s.options.note = Some(error.to_string());
                    }
                    Err(error) if method == "feishu.permissions.audit" => {
                        s.options.accept_audit(Audit::unavailable(error.to_string()))
                    }
                    Err(error) if method == "feishu.card_footer.test" => {
                        s.options.preview = Some(Err(error.to_string()))
                    }
                    Ok(ResultData::Revoked(grants)) => s.accept_revocation(grants),
                    Err(error) if method == "feishu.grants.revoke" => {
                        s.revoke_error = Some(error.to_string());
                    }
                    Err(error) if installing => {
                        // A failed integration write must not reset the Feishu
                        // registration flow or move the entire page to the top.
                        s.agent_error = Some(error.to_string());
                    }
                    Err(_) if polling && s.options.grant => {
                        s.cancel_scan();
                        s.options.grant_failed();
                    }
                    Err(_) if polling => {
                        // Keep registration errors inside the card. RPC errors can
                        // contain an authorization URL and are not display text.
                        s.scan = Scan::Failed;
                    }
                    Err(error) if bot_write.is_some() => {
                        s.reject_bot_write(bot_write.unwrap(), error, this.prefs.language);
                    }
                    Err(_) if method.starts_with("mesh.") => {
                        s.hosts.mesh_error = Some(match method {
                            "mesh.enable" => "Cannot enable discovery. Check this server’s token.",
                            _ => "Could not update discovery. Try again.",
                        });
                        this.poll_host_status(cx);
                        this.poll_mesh(cx);
                    }
                    Err(error) => {
                        s.options.pending = None;
                        s.options.grant = false;
                        s.cancel_scan();
                        s.reset_scroll();
                        s.error = Some(error.to_string());
                    }
                    Ok(ResultData::Saved(settings)) => {
                        s.accept_saved(*settings);
                    }
                    Ok(ResultData::Config(settings)) => {
                        s.accept_initial_config(*settings);
                        this.read_local_status(cx);
                    }
                    Ok(ResultData::Local(report)) => {
                        s.accept_local(*report);
                        this.poll_local(cx);
                    }
                    Ok(ResultData::Mesh(mesh)) => {
                        if let Some(report) = &mut s.hosts.report {
                            report.mesh = Some(mesh);
                            report.mesh_failed = false;
                        }
                        s.hosts.mesh_error = None;
                        this.poll_host_status(cx);
                        this.poll_mesh(cx);
                    }
                    Ok(ResultData::Hosts(report)) => {
                        s.accept_hosts(*report, params_apply);
                        // The short local rebind checks must not trigger one
                        // directory request per second on a remote relay.
                        if params_apply || !s.hosts.checking_listener() {
                            this.refresh_relay_machines(cx);
                        }
                        this.poll_mesh(cx);
                        this.poll_host_status(cx);
                    }
                    Ok(ResultData::Web(..)) => unreachable!("Web Shell writes complete independently"),
                    Ok(ResultData::Updated(report, notice)) => {
                        s.accept_report(report, read_revision, web_revision);
                        test_footer = s.sync_options();
                        s.finish_bot_update(bot_write, method == "feishu.registration.poll");
                        if installing {
                            s.agent_error = (!notice.is_empty()).then_some(notice);
                        } else if !notice.is_empty() {
                            s.error = Some(notice);
                        }
                        s.sync_defaults(this.prefs.language, applying_defaults);
                        if method.starts_with("feishu.schedule.") {
                            s.focus = None;
                            s.dismiss_task();
                            if method != "feishu.schedule.delete" {
                                s.reset_scroll();
                            }
                        }
                    }
                    Ok(ResultData::Show(reg)) => {
                        s.scan = Scan::Showing(reg);
                        if s.options.grant {
                            this.search.target.set(Some("bot-permissions"));
                        } else {
                            s.reveal_bot_end.set(true);
                        }
                        poll = true;
                    }
                    Ok(ResultData::Pending(delay, lark)) => {
                        if lark && s.scan_lark.is_none() {
                            s.scan_lark = Some(delay == 0);
                        }
                        if let Scan::Showing(r) = &mut s.scan {
                            r.seconds += delay;
                            poll = true;
                        }
                    }
                }
                if test_footer {
                    this.bot_action(EditBot::Test, cx);
                }
                if poll {
                    this.poll_registration(cx);
                }
                cx.notify();
            });
        })
        .detach();
    }
    fn poll_registration(&mut self, cx: &mut Context<Self>) {
        let Scan::Showing(reg) = &self.services.scan else {
            return;
        };
        let generation = self.services.generation;
        let scan_epoch = self.services.scan_epoch;
        let seconds = reg.seconds;
        cx.spawn(async move |view, cx| {
            cx.background_executor()
                .timer(Duration::from_secs(seconds))
                .await;
            let _ = view.update(cx, |this, cx| {
                if generation != this.services.generation || scan_epoch != this.services.scan_epoch {
                    return;
                }
                if this.services.loading {
                    this.poll_registration(cx);
                    return;
                }
                if let Scan::Showing(reg) = &this.services.scan {
                    let params = json!({"registration_id":reg.id,"apply":true});
                    this.server_request("feishu.registration.poll", params, cx);
                }
            });
        })
        .detach();
    }
    pub(super) fn server_key(&mut self, key: &gpui::Keystroke, cx: &mut Context<Self>) -> bool {
        if !matches!(
            self.settings_page,
            SettingsTab::Server | SettingsTab::Integrations | SettingsTab::AgentCommands | SettingsTab::Schedules | SettingsTab::RemoteHosts
        ) {
            return false;
        }
        if self.services.unavailable() {
            return self.services.local.label_key(key, cx);
        }
        // The IME owns navigation and confirmation until the composition ends.
        if let Some((line, value, _)) = self.services.active_line() {
            if line.marked(value).is_some() {
                if key.key == "escape" {
                    line.blur();
                    cx.notify();
                }
                return true;
            }
        }
        if self.settings_page == SettingsTab::AgentCommands && self.services.commands.visible() {
            return self.command_key(key, cx);
        }
        if self.services.routes.visible() {
            return self.route_key(key, cx);
        }
        if self.settings_page == SettingsTab::RemoteHosts {
            if self.services.closing_editor.is_some()
                || self.host_label_key(host_editor::Surface::Settings, key, cx)
            {
                return true;
            }
            if self.services.editor.is_some() {
                if !self.editor_key(key, cx) {
                    self.service_text_key(key, cx);
                }
                return true;
            }
            if self.host_key(key, cx) {
                return true;
            }
        }
        if self.services.task_menu.is_some() {
            if matches!(key.key.as_str(), "enter" | "space") {
                self.commit_task_menu(None, cx);
            } else if !self.task_menu_prefix(key) {
                self.services.task_menu_key(&key.key);
            }
            cx.notify();
            return true;
        }
        if self.settings_page == SettingsTab::Server && self.local_key(key,cx) { return true; }
        if self.services.focus == Some(Field::TabTemplate) {
            if matches!(key.key.as_str(), "escape" | "enter" | "tab") {
                self.services.blur();
                cx.notify();
                return true;
            }
            let handled = self.service_text_key(key, cx);
            self.commit_naming_template();
            return handled;
        }
        if self.settings_page == SettingsTab::Integrations
            && (self.oauth_key(key, cx) || self.owner_key(key, cx) || self.web_key(key, cx) || self.bot_key(key, cx))
        {
            return true;
        }
        let s = &mut self.services;
        if s.dialog.is_some() {
            self.schedule_dialog_key(key,cx);
            return true;
        }
        if s.closing_task.is_some() { return true; }
        if s.draft.is_some() {
            if let Some(selection) = s.current_task_error_selection() {
                if selection.key(key, cx) { return true; }
                s.task_error_selection = None;
                cx.notify();
            }
            match key.key.as_str() {
                "escape" => self.service_action(Action::Cancel, cx),
                "enter" if key.modifiers.control => self.service_action(Action::SaveTask, cx),
                "tab" if !s.loading => {
                    s.next_field(key.modifiers.shift);
                    cx.notify();
                }
                _ if s.loading || s.focus.is_none() => return true,
                _ => { self.service_text_key(key, cx); }
            }
            return true;
        }
        if key.key == "escape"
            && s.focus.is_none()
            && (s.scan.active()
                || s.draft.is_some()
                || s.manual)
        {
            let action = if s.scan.active() {
                Action::CancelScan
            } else if s.manual && s.draft.is_none() {
                // Use the disclosure transition and keep any in-flight save valid.
                Action::Manual
            } else {
                Action::Cancel
            };
            self.service_action(action, cx);
            return true;
        }
        self.service_text_key(key, cx)
    }
    pub(super) fn commit_naming_template(&mut self) {
        if self.services.focus == Some(Field::TabTemplate)
            && self.prefs.clear_tab_template != self.services.naming_draft
        {
            self.prefs.clear_tab_template.clone_from(&self.services.naming_draft);
            self.prefs.save();
        }
    }

    fn service_text_key(&mut self, key: &gpui::Keystroke, cx: &mut Context<Self>) -> bool {
        Self::form_text_key(&mut self.services, key, cx)
    }

    fn form_text_key(s: &mut State, key: &gpui::Keystroke, cx: &mut Context<Self>) -> bool {
        if s.focus.is_none() { return false; }
        if key.modifiers.alt {
            return false;
        }
        let previous = s.previous_address();
        if let Some((line, value, secret)) = s.active_line() {
            if let Some(changed) = line.key(value, key, secret, cx) {
                if changed {
                    s.line_edited(previous, false);
                }
                cx.notify();
                return true;
            }
        }
        match key.key.as_str() {
            "escape" => s.blur(),
            "tab" => s.next_field(key.modifiers.shift),
            "enter" => s.next_field(false),
            _ if !key.modifiers.control => {
                if let Some(text) = &key.key_char {
                    s.insert(text);
                }
            }
            _ => return false,
        }
        cx.notify();
        true
    }

    fn service_action(&mut self, action: Action, cx: &mut Context<Self>) {
        use Action::*;
        cx.notify();
        let s = &mut self.services;
        if s.unavailable() {
            if matches!(action, Retry) {
                s.begin_connection();
            }
            return;
        }
        if s.hosts.confirming_removal() { return; }
        if let Some(dialog) = &mut s.dialog {
            match action {
                Cancel => {dialog.close(); return;}
                ConfirmDelete if dialog.delete_id().is_some() && !s.loading => {}
                _ => return,
            }
        }
        if s.draft.is_some() && s.loading || s.closing_task.is_some() {
            return;
        }
        if !s.allows_action(&action) {
            return;
        }
        // Reverting a name must not interrupt an edit in the port field.
        if matches!(action, Local(local::Edit::Revert)) && matches!(s.focus, Some(Field::Port | Field::NodeName)) {
            self.local_action(local::Edit::Revert, cx);
            return;
        }
        // Return submits the draft without redirecting the next keystroke
        // into sidebar search. A validation error keeps its editor too.
        if let Local(local::Edit::Apply(field)) = action {
            if s.focus == Some(field) {
                s.settle_local_input();
                self.local_action(local::Edit::Apply(field), cx);
                return;
            }
        }
        if matches!(action, Host(HostAction::Apply))
            && matches!(s.focus, Some(Field::RelayAddress | Field::RelayToken | Field::RelayName))
        {
            if s.active_line().is_some_and(|(line, text, _)| line.marked(text).is_some()) {
                return;
            }
            s.hosts.settle_input();
            self.host_action(HostAction::Apply, cx);
            return;
        }
        s.blur_line();
        s.hosts.blur_fields();
        s.web_panel.deselect();
        s.owner_label.clear();
        s.oauth.deselect();
        s.local.deselect();
        s.reveal_field.set(None);
        s.task_menu = None;
        s.task_error_selection = None;
        s.focus = None;
        let (method, params) = match action {
            Command(edit) => {
                self.command_action(edit, cx);
                return;
            }
            OAuth(command) => {
                self.oauth_action(command, cx);
                return;
            }
            Bot(action) => {
                self.bot_action(action, cx);
                return;
            }
            Host(action) => {
                self.host_action(action, cx);
                return;
            }
            Local(edit) => {
                self.local_action(edit,cx);
                return;
            }
            Retry if matches!(self.settings_page,SettingsTab::Server | SettingsTab::RemoteHosts) => {
                ("server.get_config", json!({}))
            }
            Retry => ("", Value::Null),
            ResetTemplate => {
                s.form_lines[Field::TabTemplate as usize] = Default::default();
                self.prefs.clear_tab_template = crate::session_clear::DEFAULT.to_owned();
                self.prefs.save();
                return;
            }
            ClearNaming(on) => {
                self.prefs.reset_tab_on_clear = on;
                self.prefs.save();
                return;
            }
            ToggleAgents(enabled) => integrations::agent_change(enabled, None),
            Naming(value) => integrations::agent_change(true, Some(value)),
            Web(enabled) => {
                s.web_panel.hide(&s.scroll);
                s.web_panel = Default::default();
                ("webshell.set_enabled", json!({"enabled":enabled}))
            }
            Rotate => {
                s.web_panel.error = None;
                s.web_panel.note = None;
                ("webshell.rotate", json!({}))
            }
            Reveal => {
                if s.web().is_some_and(|w| w.url.is_some()) {
                    s.web_panel.reveal = !s.web_panel.reveal;
                }
                return;
            }
            Qr => {
                if s.web().is_some_and(|w| w.url.is_some()) {
                    s.web_panel.show_qr(!s.web_panel.qr, &s.scroll);
                }
                return;
            }
            Copy => {
                if let Some(url) = s.web().and_then(|web| web.url.clone()) {
                    s.web_panel.copy(url, cx);
                }
                return;
            }
            Open(url) => {
                if ok_url(&url) {
                    cx.open_url(&url);
                }
                return;
            }
            Manual => {
                s.bot_error = None;
                s.sync_bot_draft();
                s.transition = Some((Instant::now(), s.progress));
                s.manual = !s.manual;
                s.focus = s.manual.then_some(Field::AppId);
                if s.manual {
                    self.search.blur();
                    s.reveal_bot_end.set(true);
                }
                return;
            }
            Reconfigure => {
                s.toggle_change();
                return;
            }
            Register => {
                if s.scan.active() {
                    return;
                }
                let domain = s.bot().filter(|b| b.availability != Availability::Unconfigured)
                    .map(|b| b.domain.as_str()).unwrap_or(&s.domain);
                ("feishu.registration.begin", json!({"domain":if domain=="lark"{"lark"}else{"feishu"}}))
            }
            CancelScan => {
                s.cancel_scan();
                return;
            }
            CopyPermissions => {
                if !s.manual { return; }
                cx.write_to_clipboard(ClipboardItem::new_string(integrations::permission_json()));
                let copied = Instant::now();
                s.copied_permissions = Some(copied);
                cx.spawn(async move |view, cx| {
                    cx.background_executor().timer(Duration::from_secs(2)).await;
                    let _ = view.update(cx, |v, cx| {
                        if v.services.copied_permissions == Some(copied) {
                            v.services.copied_permissions = None;
                            cx.notify();
                        }
                    });
                }).detach();
                return;
            }
            Connect => {
                if !s.can_connect() {
                    return;
                }
                (
                    "feishu.update_config",
                    json!({"patch":{"app_id":s.app_id.trim(),"app_secret":s.secret.trim(),"domain":if s.domain=="lark"{"lark"}else{"feishu"},"enabled":true}}),
                )
            }
            Cancel => {
                s.generation += 1;
                s.options.grant = false;
                s.cancel_scan();
                s.error = None;
                s.manual = false;
                s.clear_bot_secret();
                s.dismiss_task();
                return;
            }
            ForgetOwner(_) => ("feishu.update_config", json!({"patch":{"owner_open_id":""}})),
            Revoke(target) => {
                s.revoke_error = None;
                ("feishu.grants.revoke", target.params())
            }
            Patch(patch) => ("feishu.update_config", json!({"patch":patch})),
            Go(link) => {
                let (page, target) = link.route(self.search.server_only);
                self.open_settings_page(page);
                self.search.target.set(target);
                return;
            }
            Focus(key) => {
                self.search.blur();
                if key == Field::TabTemplate {
                    s.naming_draft.clone_from(&self.prefs.clear_tab_template);
                }
                s.focus = Some(key);
                if let Some((line, value, _)) = s.active_line() {
                    line.focus(value, false);
                }
                return;
            }
            Edit(id) => {
                let task = s
                    .report
                    .as_ref()
                    .and_then(|r| r.schedule.as_ref().ok())
                    .and_then(|r| r.tasks.iter().find(|t| t["id"] == id));
                if !id.is_empty() && task.is_none() {
                    return;
                }
                let agent = s.bot()
                    .and_then(|b| b.bridge["default_launcher_agent"].as_str())
                    .unwrap_or("codex");
                s.draft = Some(TaskDraft::read(task.unwrap_or(&Value::Null), agent));
                s.task_preview = None;
                s.error = None;
                s.closing_task = None;
                s.task_scroll = Default::default();
                s.task_indicator = Default::default();
                s.task_progress = 0.;
                s.task_transition = Some((Instant::now(), 0.));
                self.search.blur();
                for line in &mut s.form_lines[Field::Name as usize..Field::DefaultTarget as usize] {
                    *line = Default::default();
                }
                for key in [Field::Prompt, Field::Script] {
                    s.form_lines[key as usize].enable_multiline();
                }
                s.focus = Some(Field::Name);
                if let Some((line, value, _)) = s.active_line() {
                    line.start_edit(value);
                }
                return;
            }
            Runs(id) => {
                self.show_schedule_dialog(id,false,cx);
                return;
            }
            Delete(id) => {
                self.show_schedule_dialog(id,true,cx);
                return;
            }
            ConfirmDelete => {
                let Some(dialog) = &mut s.dialog else {return};
                let Some(id)=dialog.delete_id().map(str::to_owned) else{return};
                dialog.close();
                ("feishu.schedule.delete", json!({"id":id}))
            }
            Task(method, id) => {
                if !s.report.as_ref().is_some_and(|report| {
                    report.features.schedules
                        && report.bot.as_ref().is_ok_and(|bot| bot.availability == Availability::Enabled)
                        && report.schedule.as_ref().is_ok_and(|schedule| {
                            schedules::accepts_command(schedule, &id, method)
                        })
                }) {
                    return;
                }
                (method, json!({"id":id}))
            }
            ScriptEnabled | Silent | Missed => {
                s.error = None;
                let Some(d) = &mut s.draft else { return };
                match action {
                    ScriptEnabled => d.script_enabled = !d.script_enabled,
                    Silent => d.silent = !d.silent,
                    Missed => d.missed = !d.missed,
                    _ => {}
                }
                return;
            }
            SaveTask => {
                let Some(d) = &s.draft else { return };
                match d.fields(self.prefs.language) {
                    Ok(fields) if d.id.is_empty() => ("feishu.schedule.add", fields),
                    Ok(fields) => ("feishu.schedule.update", json!({"id":d.id,"patch":fields})),
                    Err(e) => {
                        s.error = Some(e.to_string());
                        return;
                    }
                }
            }
            CalendarCheck => ("feishu.schedule.cli",json!({"subcommand":"schedule.calendars","args":{"refresh":true}})),
            Dedicated => {
                s.defaults_error = None;
                if let Some(d) = &mut s.defaults {
                    d.dedicated = !d.dedicated;
                }
                return;
            }
            DefaultsReset => {
                s.reset_defaults(self.prefs.language);
                s.error = None;
                return;
            }
            DefaultsApply => {
                let Some(d) = &s.defaults else { return };
                match d.patch(self.prefs.language) {
                    Ok(patch) => ("feishu.update_config", json!({"patch":patch})),
                    Err(e) => {
                        s.defaults_error = Some(e.to_string());
                        s.scroll.scroll_to_bottom();
                        return;
                    }
                }
            }
        };
        self.server_request(method, params, cx);
    }
}
async fn server_update(
    client: &FugueClient,
    method: &str,
    params: Value,
) -> anyhow::Result<ResultData> {
    if method.starts_with("agent.commands.") {
        return client.call_rpc_async(method, params).await.map(ResultData::Command);
    }
    if method.starts_with("mesh.") {
        let value = client.call_rpc_async(method, params).await?;
        return Ok(ResultData::Mesh(serde_json::from_value(value)?));
    }
    if matches!(method, "server.get_config" | "server.set_config") {
        return Ok(ResultData::Hosts(Box::new(
            crate::host_settings::HostSettings::load(client, method, params).await?,
        )));
    }
    if matches!(method, "webshell.set_enabled" | "webshell.rotate") {
        // Like ServerSettingsStore.change, read back what was retained even
        // after a rejected write. Fall back to a usable direct response.
        let write = client.call_rpc_async(method, params).await
            .and_then(|v| Ok(serde_json::from_value::<Web>(v)?));
        let current = client.call_rpc_async("webshell.status", json!({})).await
            .ok().and_then(|v| serde_json::from_value(v).ok());
        let error = write.as_ref().err().map(ToString::to_string);
        return Ok(ResultData::Web(match current { Some(web) => web, None => write? }, error));
    }
    let mut notice = String::new();
    if !method.is_empty() {
        let reply = if method == "feishu.update_config" {
            Report::update_bot(client, &params["patch"]).await?
        } else {
            client.call_rpc_async(method, params).await?
        };
        match method {
            "feishu.schedule.cli" => {
                let tasks = client.call_rpc_async("feishu.schedule.cli",json!({"subcommand":"schedule.list","args":{}})).await.ok();
                return Ok(ResultData::Calendars(reply,tasks));
            }
            "feishu.grants.revoke" => return Ok(ResultData::Revoked(serde_json::from_value(reply)?)),
            "feishu.cli" => return Ok(ResultData::Chats(feishu::chats(&reply))),
            "feishu.permissions.audit" => return Ok(ResultData::Permissions(Audit::read(&reply))),
            "feishu.card_footer.test" => return Ok(ResultData::Preview(feishu::preview(&reply))),
            _ => {}
        }
        if method == "feishu.registration.begin" {
            let id = string(&reply, "registration_id");
            let url = string(&reply, "verification_url");
            anyhow::ensure!(
                !id.is_empty() && ok_url(url) && url.starts_with("https://"),
                "Invalid registration link"
            );
            return Ok(ResultData::Show(Registration {
                id: id.into(),
                url: url.into(),
                seconds: reply["interval"].as_u64().unwrap_or(5).clamp(1, 120),
            }));
        }
        if method == "feishu.registration.poll" {
            match string(&reply, "status") {
                status @ ("pending" | "slow_down") => {
                    let lark = string(&reply, "tenant_brand").eq_ignore_ascii_case("lark");
                    return Ok(ResultData::Pending(if status == "pending" { 0 } else { 5 }, lark));
                }
                "completed" => {}
                _ => anyhow::bail!("Registration failed."),
            }
        }
        if method.starts_with("agent.integrations.") {
            notice = reply["steps"]
                .as_array()
                .into_iter()
                .flatten()
                .filter(|v| matches!(string(v, "change"), "foreign" | "unreadable"))
                .map(|v| string(v, "reason"))
                .collect::<Vec<_>>()
                .join("\n");
        }
    }
    Ok(ResultData::Updated(Report::load(client).await?, notice))
}
fn svg(bytes: Vec<u8>, size: f32) -> impl IntoElement {
    svg_image(bytes).size(px(size)).flex_shrink_0()
}
pub(super) fn svg_image(mut bytes: Vec<u8>) -> gpui::Img {
    // GPUI 0.2.2's SVG path hands RGBA pixels to the Windows BGRA atlas.
    // Correct the color literals in our inline SVGs, leaving the QR bits intact.
    #[cfg(windows)]
    for i in 0..bytes.len().saturating_sub(6) {
        if bytes[i] == b'#' && bytes[i + 1..i + 7].iter().all(u8::is_ascii_hexdigit) {
            bytes.swap(i + 1, i + 5);
            bytes.swap(i + 2, i + 6);
        }
    }
    gpui::img(Arc::new(gpui::Image::from_bytes(
        gpui::ImageFormat::Svg,
        bytes,
    )))
}
pub(super) fn schedule_icon(size: f32) -> impl IntoElement {
    super::settings_art::artwork(include_bytes!("../../assets/settings/Schedules.svg"), size)
}
fn feishu_icon(size: f32) -> impl IntoElement {
    svg(br##"<svg xmlns="http://www.w3.org/2000/svg" width="68" height="68" viewBox="0 0 34 34">
 <defs><linearGradient id="a" x1="0" y1="0" x2="1" y2="1"><stop stop-color="#00d1bc"/><stop offset="1" stop-color="#1b7efa"/></linearGradient></defs>
 <rect width="34" height="34" rx="8" fill="url(#a)"/><path fill="white" d="M9 15L23 9Q25 8 24 11L18 25Q17 26 16 24L14.6 19L21 12L13.5 18L9 17Q7 16 9 15Z"/></svg>"##.to_vec(),size)
}
fn sized_qr(value: &str, side: f32) -> gpui::AnyElement {
    use qrcode::{render::svg::Color, QrCode};
    match QrCode::new(value) {
        Ok(code) => {
            let width = (code.width() + 8) as f32;
            svg(
                code.render::<Color>()
                    .module_dimensions(4, 4)
                    .build()
                    .into_bytes(),
                (width * (side / width).floor().max(1.)).min(side),
            )
            .into_any_element()
        }
        Err(_) => div().child("QR code unavailable").into_any_element(),
    }
}
impl FugueWorkspace {
    fn panel(&self) -> gpui::Div {
        div()
            .w_full()
            .rounded(px(12.))
            .px(px(10.))
            .bg(self.theme().settings_group_fill())
    }
    fn detail(&self, text: impl Into<SharedString>) -> gpui::Div {
        div()
            .text_size(px(
                if self.settings_page == SettingsTab::Integrations
                    && !self.prefs.language.is_chinese()
                {
                    11.3
                } else {
                    11.
                },
            ))
            .line_height(px(14.))
            // Segoe UI Variable Small has lighter strokes than the
            // regular face used on the Scheduled Tasks page.
            .text_color({
                let t = self.theme();
                if self.settings_page == SettingsTab::Integrations
                    && !t.dark && !self.prefs.language.is_chinese()
                {
                    t.secondary.blend(t.fg_alpha(0.10))
                } else {
                    t.secondary
                }
            })
            .child(text.into())
    }
    fn server_footnote_ink(&self) -> Hsla {
        let theme = self.theme();
        if theme.dark || self.prefs.language.is_chinese() {
            theme.tertiary
        } else {
            theme.fg_alpha(0.46)
        }
    }

    fn heading(&self, label: &'static str, status: Option<(&'static str, u32)>) -> gpui::Div {
        let t = self.theme();
        let heading = div()
            .h(px(26.))
            .px(px(10.))
            .flex()
            .justify_between()
            .child(
                self.settings_group_title(label)
                    .text_color(t.foreground)
                    .when(self.settings_page == SettingsTab::Integrations
                        && !self.prefs.language.is_chinese(), |d| d.relative().bottom(px(1.))),
            )
            .when_some(status, |d, (title, color)| {
                d.child(
                    div()
                        .flex()
                        .items_center()
                        .h(px(18.))
                        .gap(px(6.))
                        .text_size(px(11.))
                        .text_color(t.tertiary)
                        .child(div().size(px(7.)).rounded_full().bg(if color == 0 {
                            hsla(0., 0., if t.dark { 1. } else { 0. }, 0.225)
                        } else {
                            rgb(color).into()
                        }))
                        .child(self.tr(title)),
                )
            });
        let id = match label {
            "Coding Agents" => "coding-agents",
            "Web Shell" => "web-shell",
            "Feishu" => "feishu-bridge",
            "Relay Server" => "remote-hosts-relay",
            "Machines on the Relay" => "remote-hosts-discovery",
            "Connect to This PC" => "remote-hosts-this-mac",
            "Configured Hosts" => "remote-hosts",
            "Discovered Servers" => "remote-hosts-mesh",
            _ => return heading,
        };
        self.anchor(id, heading)
    }
    fn button(
        &self,
        id: impl Into<gpui::ElementId>,
        text: &'static str,
        action: Action,
        primary: bool,
        cx: &mut Context<Self>,
    ) -> gpui::Stateful<gpui::Div> {
        let t = self.theme();
        let enabled = self.services.allows_action(&action)
            && match action {
                Action::Connect => self.services.can_connect(),
                Action::Bot(EditBot::Grant) => !self.services.scan.active(),
                Action::Bot(EditBot::Test) => !self.services.options.footer.trim().is_empty(),
                Action::Bot(EditBot::Audit) => !self.services.options.audit_loading,
                Action::Bot(EditBot::RefreshChats) => !self.services.options.chats_loading,
                _ => true,
            };
        let id: gpui::ElementId = id.into();
        let key = SharedString::from(format!("server-{id}"));
        let buttons = &self.switches.pressed;
        // ServerSettingsHosting uses the page's capsule buttons in the
        // helper, but the terminal uses system buttons on its sheets.
        use settings_switch::ButtonShape;
        let shape = match action {
            Action::Cancel | Action::ConfirmDelete
                if self.services.dialog.as_ref().is_some_and(schedules::Dialog::is_delete_alert) =>
                    ButtonShape::Rounded(7.),
            Action::Cancel if !self.search.server_only => ButtonShape::Rounded(6.),
            _ if primary => ButtonShape::Rounded(6.),
            _ => ButtonShape::Capsule,
        };
        let activate = cx.listener(move |this, _: &MouseUpEvent, _, cx| {
            this.service_action(action.clone(), cx);
        });
        if !primary {
            return buttons.shaped_form_button(key, enabled, t.foreground, shape, activate)
                .child(self.tr(text));
        }
        let button = if enabled {
            buttons.shaped_card(key, 0.65, shape, activate)
        } else {
            if buttons.held(&key).is_some() {
                buttons.cancel();
            }
            div().id(key).rounded(px(6.)).opacity(0.45)
        };
        button
            .h(px(24.))
            .px(px(12.))
            .flex()
            .items_center()
            .justify_center()
            .text_size(px(12.5))
            .whitespace_nowrap()
            .bg(self.settings_tint(&t))
            .text_color(t.accent_on_solid)
            .child(self.tr(text))
    }
    fn toggle(
        &self,
        label: &'static str,
        description: &'static str,
        on: bool,
        action: Action,
        height: f32,
        cx: &mut Context<Self>,
    ) -> gpui::Div {
        div()
            .flex()
            .w_full()
            .items_center()
            .min_h(px(height))
            .gap(px(26.))
            .when(matches!(action, Action::Web(_)) && self.services.web_change.is_some(),
                |d| d.gap(px(12.)))
            .py(px(6.))
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .child(self.settings_row_title(label).line_height(px(17.)))
                    .when(!description.is_empty(), |d| {
                        d.child(self.detail(self.tr(description)).mt(px(1.)))
                    }),
            )
            .when_some(match action {
                Action::ToggleAgents(_) => self.services.agent_progress(),
                Action::Web(_) => self.services.web_change,
                _ => None,
            }, |d, start|
                d.child(hosts::applying_indicator(start,self.theme().secondary,
                    self.prefs.motion!=Motion::Off&&!crate::config::reduce_motion())))
            .child(
                self.settings_switch(label, on, self.services.allows_action(&action), cx.listener(move |this, _, _, cx| {
                    this.service_action(action.clone(), cx)
                })),
            )
    }
    fn service_field_down(&mut self, key: Field, event: &MouseDownEvent, cx: &mut Context<Self>) {
        if self.services.closing_task.is_some() || !self.services.allows_action(&Action::Focus(key)) {
            return;
        }
        if self.services.focus != Some(key) {
            self.service_action(Action::Focus(key), cx);
            if self.services.focus != Some(key) { return; }
        }
        if let Some((line, value, _)) = self.services.active_line() {
            line.down(value, event);
            cx.stop_propagation();
            cx.notify();
        }
    }
    fn service_field(
        &self,
        key: Field,
        label: &'static str,
        value: &str,
        hint: &'static str,
        cx: &mut Context<Self>,
    ) -> gpui::Div {
        let t = self.theme();
        let active = self.services.focus == Some(key);
        div()
            .w_full()
            .flex()
            .items_center()
            .min_h(px(36.))
            .py(px(4.))
            .gap(px(8.))
            .text_size(px(12.))
            .when(key == Field::Secret, |d| d.gap(px(6.)))
            .child(div().when(matches!(key, Field::AppId | Field::Secret), |d| d.flex_1().min_w_0())
                .when(!matches!(key, Field::AppId | Field::Secret), |d| d.w(px(140.))).child(self.tr(label)))
            .child(
                div()
                    .id(("server-input", key as usize))
                    .when(key == Field::Secret, |d| d.w(px(184.)))
                    .when(key == Field::AppId, |d| d.w(px(210.)))
                    .when(!matches!(key, Field::AppId | Field::Secret), |d| d.flex_1())
                    .min_w_0()
                    .cursor_text()
                    .bg(t.surface)
                    .rounded(px(6.))
                    .border_1()
                    .border_color(if active {
                        t.accent_solid
                    } else {
                        t.border_alpha(0.6)
                    })
                    .px(px(8.))
                    .h(px(28.)).flex().items_center().overflow_hidden()
                    .child(self.services.form_lines[key as usize].field(
                        value, self.tr(hint), active,
                        key == Field::Secret && !self.services.reveal_draft, false, 12., t,
                    ))
                    .on_mouse_down(MouseButton::Left, cx.listener(move |this, e, _, cx| {
                        this.service_field_down(key, e, cx);
                    })),
            )
            .when(key == Field::Secret, |d| {
                let reveal = self.services.reveal_draft;
                let tip = self.tr(if reveal { "Hide App Secret" } else { "Show App Secret" });
                d.child(div().id("bot-secret-eye").size(px(20.)).flex().items_center().justify_center()
                    .cursor_pointer().rounded(px(5.)).hover(move |e| e.bg(t.hover_fill()))
                    .tooltip(move |_, cx| update_notice::detail(tip, t, cx))
                    .child(hosts::symbol(if reveal {
                        "M2 2L18 18 M6 6Q3 7 1 10Q6 17 13 14 M9 5Q15 4 19 10L16 13"
                    } else {
                        "M1 10Q10 -1 19 10Q10 21 1 10 M7 10A3 3 0 1 1 13 10A3 3 0 1 1 7 10"
                    }, t.secondary, 16.))
                    .on_click(cx.listener(|this,_,_,cx| {
                        if this.services.manual && !this.services.loading {
                            this.services.reveal_draft = !this.services.reveal_draft;
                            cx.notify();
                        }
                    })))
            })
    }
    fn server_error(&self, err: String, cx: &mut Context<Self>) -> gpui::Div {
        div()
            .flex()
            .items_center()
            .px(px(10.))
            .gap(px(10.))
            .py(px(6.))
            .child(self.detail(err).flex_1().text_color(rgb(0xd04d48)))
            .child(self.button("reload-server", "Retry", Action::Retry, false, cx))
    }
    pub(super) fn server_page(&self, cx: &mut Context<Self>) -> gpui::AnyElement {
        let s = &self.services;
        if self.services.unavailable() { return self.connection_page(cx); }
        if self.settings_page == SettingsTab::Server { return self.local_page(cx); }
        let mut root = div().pt(px(12.)).text_size(px(13.)).line_height(px(18.));
        if self.settings_page == SettingsTab::RemoteHosts {
            return root.child(self.host_page(cx)).into_any_element();
        }
        if let Some(error) = s.error.as_ref().filter(|_| s.draft.is_none()) {
            root = root.child(self.server_error(error.clone(), cx));
        }
        if self.settings_page == SettingsTab::Integrations && s.loading && s.report.is_none() {
            return root
                .when(!self.prefs.language.is_chinese(), |d| d.font_family("Segoe UI Variable Small"))
                .child(self.heading("Coding Agents", None))
                .child(self.agents_panel(&Agents { harnesses: vec![] }, cx))
                .into_any_element();
        }
        if s.loading && !s.scan.active() && s.report.is_none() {
            root = root.child(self.detail(self.tr("Loading…")).px(px(10.)).pb(px(6.)));
        }
        if let Some(report) = &s.report {
            root = root.child(if self.settings_page == SettingsTab::AgentCommands {
                self.commands_page(report, cx)
            } else if self.settings_page == SettingsTab::Integrations {
                self.integrations(report, cx)
            } else {
                self.schedules(report, cx)
            });
        }
        root.into_any_element()
    }
}
#[cfg(all(windows, feature = "visual-tests"))]
impl FugueWorkspace {
    pub(super) fn fixture_agent_update(&mut self, phase: &str, cx: &mut Context<Self>) {
        let s = &mut self.services;
        if matches!(phase, "unsupported" | "unsupported-zh" | "status-error" | "restored") {
            let mut report = Report::empty();
            report.agent_launch = !phase.starts_with("unsupported");
            if phase == "status-error" {
                report.agents = Err(anyhow::anyhow!("Could not read agent status."));
            }
            let available = report.agent_launch;
            s.report = Some(report);
            s.loaded = Some(Instant::now());
            self.prefs.language = if phase == "unsupported-zh" {
                Language::SimplifiedChinese
            } else {
                Language::English
            };
            assert_eq!(s.allows_action(&Action::ToggleAgents(true)), phase == "restored");
            assert_eq!(s.allows_action(&Action::ClearNaming(true)), available);
            assert_eq!(s.scroll_target(SettingsTab::Integrations, "session-clear-tab-naming"),
                       Some(if available { "session-clear-tab-naming" } else { "coding-agents" }));
            assert!(s.allows_action(&Action::Register));
            cx.notify();
            return;
        }
        if phase == "schedule-refresh" {
            assert_eq!(self.settings_page, SettingsTab::Schedules);
            s.report.as_mut().unwrap().bot.as_mut().unwrap().schedule = json!({"max_run_hours":9});
            s.reset_defaults(self.prefs.language);
            s.defaults.as_mut().unwrap().title = "Unapplied title".into();
            s.changed("feishu_schedules");
            cx.notify();
            return;
        }
        if phase == "schedule-refreshed" {
            assert!(s.loaded.is_some());
            let draft = s.defaults.as_ref().unwrap();
            assert_eq!(draft.title, "Unapplied title");
            assert_eq!(draft.limit, "4");
            return;
        }
        if phase == "reading" {
            s.report = None;
            s.loading = true;
            s.loaded = None;
            cx.notify();
            return;
        }
        if phase == "ready" {
            assert!(s.installing_agents.is_none() && s.report.is_none());
            s.loading = false;
            self.load_settings_if_needed(cx);
            cx.notify();
            return;
        }
        let a = s.report.as_mut().unwrap().agents.as_mut().unwrap();
        match phase {
            "update" => {
                let h = &mut a.harnesses[0];
                h.session_naming = true;
                h.items = vec![IntegrationItem { kind: "skill".into(), state: "outdated".into() }];
                s.fixture_agent_failure = true;
                s.loaded = Some(Instant::now());
                cx.notify();
            }
            "busy" => assert!(s.loading && s.installing_agents.is_some() && s.agent_error.is_none()),
            "error" => assert!(!s.loading && s.agent_error.is_some() && a.naming() && a.needs_update()),
            "current" => assert!(!s.loading && s.agent_error.is_none() && a.naming() && !a.needs_update()),
            "off" => assert!(!s.loading && !a.enabled()),
            _ => unreachable!(),
        }
    }

    pub(super) fn fixture_relay_link(&mut self, web: bool, cx: &mut Context<Self>) {
        let link = if web { ServiceLink::WebRelay } else { ServiceLink::FeishuRelay };
        self.service_action(Action::Go(link), cx);
    }

    pub(super) fn fixture_bot_connect(&mut self, pending: bool, cx: &mut Context<Self>) {
        let s = &mut self.services;
        assert!(s.manual && s.reconfigure && s.loading == pending);
        assert_eq!(s.secret, "dummy-fixture");
        if pending {
            let (write, _) = s.bot_write.take().unwrap();
            assert_eq!(write, BotWrite::Connect);
            assert!(!s.can_connect() && s.bot_error.is_none());
            s.loading = false;
            s.reject_bot_write(write, anyhow::anyhow!("dummy-fixture"), self.prefs.language);
            cx.notify();
        } else {
            assert!(s.can_connect() && s.error.is_none() && !s.reveal_draft);
            assert!(!s.bot_error.as_deref().unwrap().contains("dummy-fixture"));
            assert_eq!(s.app_id, "demo");
        }
    }

    pub(super) fn fixture_scan_cancel(&mut self, cx: &mut Context<Self>) {
        let epoch = self.services.scan_epoch;
        assert!(self.services.scan.active());
        assert!(self.server_key(&gpui::Keystroke::parse("escape").unwrap(), cx));
        assert_ne!(self.services.scan_epoch, epoch);
        assert!(!self.services.loading && !self.services.scan.active());
        eprintln!("Feishu scan cancelled on Escape without a server request");
    }

    pub(super) fn check_platform(&self, open: bool, domain: &str) {
        let s = &self.services;
        assert_eq!(s.task_menu.is_some(), open);
        assert_eq!(s.domain, domain);
        assert!(s.manual && s.app_id == "cli_preview" && s.secret == "dummy-fixture");
        assert!(!s.reveal_draft && !s.loading);
    }
    pub(super) fn fixture_schedule_refresh(&mut self, paused: bool, cx: &mut Context<Self>) {
        assert_eq!(self.settings_page, SettingsTab::Schedules);
        assert_eq!(self.switches.pressed.has_active_press(), paused);
        assert!(!self.services.loading && self.services.error.is_none());
        let report = self.services.report.as_mut().unwrap();
        let task = &mut report.schedule.as_mut().unwrap().tasks[0];
        assert_eq!(task["id"], "test");
        task["state"] = if paused { json!("paused") } else { json!("active") };
        cx.notify();
    }
    pub(super) fn task_menu_visible(&self)->bool { self.services.task_menu.is_some() }
    pub(super) fn task_picker_point(&self) -> gpui::Point<gpui::Pixels> {
        self.services.task_agent_button.get().center()
    }
    pub(super) fn defaults_point(&self, group:bool) -> gpui::Point<gpui::Pixels> {
        self.services.default_buttons[usize::from(group)].get().center()
    }
    pub(super) fn fixture_service_page(&mut self, name: &str, cx: &mut Context<Self>) {
        assert!(std::env::var_os("FUGUE_GPUI_DEV_DIR").is_some());
        if name == "settings-integrations-manual" {
            self.service_action(Action::Go(ServiceLink::Feishu), cx);
            assert_eq!(self.settings_page, SettingsTab::Integrations);
            self.navigate_settings(false);
            assert_eq!(self.settings_page, SettingsTab::Schedules);
            self.navigate_settings(true);
            assert_eq!(self.settings_page, SettingsTab::Integrations);
        }
        let tab = if name.starts_with("settings-integrations") {
            SettingsTab::Integrations
        } else {
            SettingsTab::Schedules
        };
        self.open_settings_page(tab);
        self.services = Default::default();
        self.load_settings_if_needed(cx);
        self.prefs.dark_mode = false;
        self.prefs.language = Language::English;
        if let Some(state) = name.strip_prefix("settings-integrations-feishu-") {
            self.fixture_bot(state, cx);
            return;
        }
        let mut r = Report::empty();
        match name {
            "settings-integrations-manual"
            | "settings-integrations-manual-selection"
            | "settings-integrations-manual-ime" => {
                self.service_action(Action::Manual, cx);
                self.services.insert("cli_preview");
                assert!(self.server_key(&gpui::Keystroke::parse("tab").unwrap(), cx));
                self.services.insert("dummy-fixture");
                assert!(self.server_key(&gpui::Keystroke::parse("ctrl-a").unwrap(), cx));
                assert!(self.server_key(&gpui::Keystroke::parse("backspace").unwrap(), cx));
                assert!(self.services.secret.is_empty());
                self.services.insert("dummy-fixture");
                assert!(self.services.focus == Some(Field::Secret));
            }
            "settings-integrations-scan-start" => {
                self.services.begin_scan();
                self.services.loading = true;
                self.services.scan_request = true;
            }
            "settings-integrations-scan-failed" => {
                self.services.scan = Scan::Failed;
            }
            "settings-integrations-dark" => self.prefs.dark_mode = true,
            "settings-integrations-qr" | "settings-integrations-qr-zh" => {
                if name.ends_with("-zh") {
                    self.prefs.language = Language::SimplifiedChinese;
                }
                self.services.scan = Scan::Showing(Registration {
                    id: String::new(),
                    url: "https://example.invalid/fixture".into(),
                    seconds: 60,
                })
            }
            "settings-schedules-unsupported" | "settings-integrations-unsupported" => {
                r.features = Default::default();
            }
            "settings-schedules-paused" => {
                r.bot = Bot::new(
                    json!({"enabled":false,"app_id":"demo","app_secret":"example"}),
                    json!({}),
                );
            }
            "settings-integrations-connected"
            | "settings-schedules-connected"
            | "settings-schedules-defaults-clean"
            | "settings-schedules-defaults-mode"
            | "settings-schedules-defaults-group"
            | "settings-schedules-defaults-menu"
            | "settings-schedules-defaults-long"
            | "settings-schedules-defaults-unknown"
            | "settings-schedules-defaults-saved"
            | "settings-schedules-defaults-dirty"
            | "settings-schedules-defaults-reset"
            | "settings-schedules-defaults-invalid"
            | "settings-schedules-defaults-title"
            | "settings-schedules-defaults-checking"
            | "settings-schedules-defaults-failed-zh"
            | "settings-schedules-defaults-disabled-dark"
            | "settings-schedules-prompt"
            | "settings-schedules-prompt-ime"
            | "settings-schedules-prompt-long"
            | "settings-schedules-reminder"
            | "settings-schedules-script"
            | "settings-schedules-validation"
            | "settings-schedules-trigger-once"
            | "settings-schedules-trigger-once-zh"
            | "settings-schedules-trigger-macro"
            | "settings-schedules-trigger-interval-dark"
            | "settings-schedules-trigger-fallback"
            | "settings-schedules-trigger-title-error"
            | "settings-schedules-trigger-zone-error"
            | "settings-schedules-trigger-range"
            | "settings-schedules-trigger-once-error"
            | "settings-schedules-trigger-interval-error"
            | "settings-schedules-trigger-corrected"
            | "settings-schedules-trigger-agent"
            | "settings-schedules-new-zh"
            | "settings-schedules-pickers"
            | "settings-schedules-group"
            | "settings-schedules-selection"
            | "settings-schedules-editor"
            | "settings-schedules-ledger"
            | "settings-schedules-ledger-zh"
            | "settings-schedules-empty"
            | "settings-schedules-runs"
            | "settings-schedules-runs-zh"
            | "settings-schedules-runs-dark"
            | "settings-schedules-runs-empty"
            | "settings-schedules-runs-range"
            | "settings-schedules-runs-live"
            | "settings-schedules-delete-dismiss"
            | "settings-schedules-delete" => {
                r.agents = Ok(Agents {
                    harnesses: vec![Harness {
                        id: "codex".into(),
                        detected: true,
                        session_naming: true,
                        items: vec![IntegrationItem {
                            kind: "skill".into(),
                            state: "current".into(),
                        }],
                    }],
                });
                r.web = Ok(Web {
                    enabled: true,
                    url: Some("https://example.invalid/shell?token=dummy-fixture".into()),
                    via: Some("lan".into()),
                    ..Default::default()
                });
                r.bot = Bot::new(
                    json!({"enabled":true,"app_id":"demo","app_secret":"example","receive_id":"fixture"}),
                    json!({"bot_name":"Fugue","connection_state":"connected"}),
                );
                r.schedule = Ok(Schedule {
                    today:None,
                    auto_update:Some(json!({"coverage_end":"2027-12-31","last_checked_at":"2026-12-15T01:00:00Z","outcome":"up_to_date"})),
                    expired:Default::default(),
                    calendars: vec![("cn".into(), "China".into()), ("team".into(), "Team calendar".into())],
                    tasks: vec![
                        json!({"id":"test","name":"Morning review","agent":"codex","state":"active","target":"inherit","trigger":{"cron":{"expression":"0 9 * * 1-5"}},"prompt":"Review yesterday’s changes."}),
                        json!({"id":"paused","name":"Weekly summary","agent":"claude","state":"paused","trigger":{"interval":{"minutes":60}},"target":"direct"}),
                    ],
                    runs: vec![],
                });
            }
            "settings-schedules-error" => {
                r.bot = Err(anyhow::anyhow!("Not connected to Fugue server"));
            }
            "settings-schedules-chinese" => self.prefs.language = Language::SimplifiedChinese,
            _ => {}
        }
        if name.starts_with("settings-integrations-qr") || name == "settings-integrations-connected" {
            self.services.scroll.scroll_to_bottom();
        }
        if name.starts_with("settings-schedules-") {
            if name.ends_with("-zh") {self.prefs.language=Language::SimplifiedChinese;}
            if name.ends_with("-dark"){self.prefs.dark_mode=true;}
            if let Ok(schedule)=&mut r.schedule {
                if name=="settings-schedules-empty"{schedule.tasks.clear();}
                if name.starts_with("settings-schedules-ledger") {
                    schedule.calendar_details(&json!({"calendars":[{"id":"cn","label":"China","status":"rest","date":"2026-12-12"}]}),
                        &json!({"tasks":[{"id":"paused","calendar_expired":true},{"id":"expired","calendar_expired":true}]}));
                    schedule.tasks[0]=json!({"id":"test","name":"Morning review","state":"active",
                        "silent":true,"target":"inherit","trigger":{"cron":{"expression":"0 9 * * 1-5","timeZoneID":"Asia/Singapore"}},
                        "calendarID":"cn","calendarDayType":"workday","nextRunAt":"2026-12-22T01:00:00Z",
                        "lastRunAt":"2026-12-21T01:01:00Z","lastRunOutcome":"failed",
                        "stats":{"dispatched":20,"completed":17,"failed":3,"skipped":1,"missed":2,"consecutiveFailures":2}});
                    schedule.tasks[1]["lastRunOutcome"]=json!("skippedCalendar");
                    schedule.tasks.push(json!({"id":"expired","name":"Digest","state":"active","calendarID":"team","target":"oc_abcdefghijklmno1234","trigger":{"interval":{"minutes":15}}}));
                    schedule.tasks.push(json!({"id":"done","name":"Check build","state":"completed","lastRunOutcome":"completed","trigger":{"once":{"at":"2026-11-01T01:00:00Z"}}}));
                }
                if name.starts_with("settings-schedules-runs") {
                    if name.ends_with("-live"){schedule.tasks[0]["id"]=json!("history-live");}
                    if !name.ends_with("-empty") && !name.ends_with("-live") {
                        for (i,outcome) in ["completed","failed","dispatched","skippedPrecondition","missed","timedOut"].iter().enumerate() {
                            let mut row=json!({"id":format!("r{i}"),"taskID":"test","outcome":outcome,"runNumber":16-i,
                                "triggerKind":if i==0{"manual"}else{"scheduled"},"startedAt":format!("2026-10-1{}T01:00:00Z",6-i),
                                "detail":(["Review completed.","The workspace was unavailable.","Waiting for the agent to finish.","Precondition not satisfied.","",""][i])});
                            if i==0 {row["completedAt"]=json!("2026-10-16T01:04:00Z");}
                            schedule.runs.push(row);
                        }
                    }
                }
            }
        }
        self.services.report = Some(r);
        self.services.reset_defaults(self.prefs.language);
        self.services.sync_options();
        self.services.options.chats_loaded = true;
        self.services.options.audit = Some(Audit::read(
            &json!({"status":"complete","granted_count":12}),
        ));
        if name == "settings-integrations-unsupported" {
            self.service_action(Action::Register, cx);
            assert!(!self.services.scan.active() && !self.services.loading);
            self.service_action(Action::Manual, cx);
            assert!(self.services.manual);
            self.search.target.set(Some("feishu-bridge"));
        }
        if name == "settings-integrations-connected" {
            assert_eq!(self.services.bot().unwrap().label(), "Connected");
        }
        if matches!(name, "settings-schedules-editor" | "settings-schedules-selection") {
            self.service_action(Action::Edit("test".into()), cx);
            self.services.open_task_menu(schedules::Picker::Trigger, Default::default());
            for key in ["end","enter"] {
                assert!(self.server_key(&gpui::Keystroke::parse(key).unwrap(),cx));
            }
            assert_eq!(
                self.services.draft.as_ref().unwrap().fields(Language::English).unwrap()["trigger"]["interval"]
                    ["minutes"],
                60
            );
        }
        if name == "settings-schedules-selection" {
            self.service_action(Action::Focus(Field::Name), cx);
        }
        if matches!(name, "settings-schedules-prompt" | "settings-schedules-prompt-ime" | "settings-schedules-prompt-long" | "settings-schedules-reminder" | "settings-schedules-script" | "settings-schedules-validation" | "settings-schedules-new-zh") {
            let new = name.ends_with("new-zh");
            if new {
                self.prefs.language = Language::SimplifiedChinese;
            }
            self.service_action(Action::Edit(if new {String::new()} else {"test".into()}), cx);
            if name.ends_with("-reminder") {
                self.services.open_task_menu(schedules::Picker::Delivery, Default::default());
                for key in ["down","enter"] {
                    assert!(self.server_key(&gpui::Keystroke::parse(key).unwrap(),cx));
                }
                assert!(self.services.draft.as_ref().unwrap().notify);
            } else if name.ends_with("-validation") {
                self.service_action(Action::ScriptEnabled, cx);
                assert!(self.services.draft.as_ref().unwrap().fields(Language::English).is_err());
                self.service_action(Action::SaveTask,cx);
                assert_eq!(self.services.error.as_deref(),Some("Precondition script cannot be empty."));
                self.services.task_scroll.scroll_to_bottom();
            } else if !new {
                let script = name.ends_with("-script");
                if script { self.service_action(Action::ScriptEnabled, cx); }
                let key = if script { Field::Script } else { Field::Prompt };
                self.service_action(Action::Focus(if script {Field::Prompt} else {Field::Title}), cx);
                assert!(self.server_key(&gpui::Keystroke::parse("tab").unwrap(), cx));
                assert_eq!(self.services.focus, Some(key));
                if script {
                    self.services.insert("#!/bin/bash\necho 1");
                    self.services.task_scroll.scroll_to_bottom();
                    self.services.reveal_field.set(None);
                } else if name.ends_with("-long") {
                    self.services.insert(&(1..=30).map(|n|format!("Line {n:02} — Review the latest results and record follow-up notes.")).collect::<Vec<_>>().join("\n"));
                } else {
                    self.services.insert("First line\nSecond line\n第三行\n\nSummarize the changes, list open questions, and explain the most important steps to verify the next release on both platforms.");
                }
            }
        }
        if matches!(name, "settings-schedules-pickers" | "settings-schedules-group") {
            self.service_action(Action::Edit("test".into()), cx);
            use schedules::Picker;
            self.services.open_task_menu(Picker::Agent, Default::default());
            self.services.task_menu_key("home");
            self.services.task_menu_key("escape");
            assert_eq!(self.services.draft.as_ref().unwrap().agent, "codex");
            if name.ends_with("-group") {
                for picker in [Picker::Calendar, Picker::Day, Picker::Target] {
                    self.services.open_task_menu(picker, Default::default());
                    self.services.task_menu_key("end");
                    self.services.task_menu_key("enter");
                }
                self.services.insert("oc_team");
                let fields=self.services.draft.as_ref().unwrap().fields(Language::English).unwrap();
                assert_eq!(fields["calendarID"],"team");
                assert_eq!(fields["calendarDayType"],"restday");
                assert_eq!(fields["target"],"oc_team");
            }
        }
        if name.starts_with("settings-schedules-runs") {
            let id=if name.ends_with("-live"){"history-live"}else{"test"};
            self.service_action(Action::Runs(id.into()),cx);
        }
        if matches!(name,"settings-schedules-delete"|"settings-schedules-delete-dismiss") {
            self.service_action(Action::Delete("test".into()), cx);
            assert_eq!(self.services.dialog.as_ref().and_then(schedules::Dialog::delete_id), Some("test"));
        }
        if let Some(state)=name.strip_prefix("settings-schedules-trigger-"){
            let r=self.services.report.as_mut().unwrap();
            let task=&mut r.schedule.as_mut().unwrap().tasks[0];
            task["stats"]=json!({"dispatched":6});
            if state=="agent" {task["agent"]=json!("future-cli");}
            r.bot.as_mut().unwrap().schedule=json!({
                "default_title_template":"{{name}} · {{agent}} #{{run}}",
                "default_time_zone":"Asia/Singapore",
                "tab_idle_close_hours":8
            });
            self.services.reset_defaults(self.prefs.language);
            self.service_action(Action::Edit("test".into()),cx);
            let s=&mut self.services;
            s.blur_line();
            s.focus=None;
            let d=s.draft.as_mut().unwrap();
            match state {
                "once"|"once-zh"|"once-error"=>{
                    d.trigger=Trigger::Once;
                    d.at=match state{
                        "once-error"=>"2027-02-29 09:00",
                        "once-zh"=>"2030-12-15 09:00",
                        _=>"2030-12-15T11:30:00+08:00",
                    }.into();
                    d.title="{{name}} · {{date}} {{weekday}} {{time}}".into();
                    if state=="once-zh"{d.name="每周进度".into();}
                }
                "macro"=>{d.cron="@daily".into();d.zone="Europe/Paris".into();d.title="{{name}} {{weekday}} {{time}} #{{run}}".into();}
                "fallback"=>{d.name.clear();d.prompt="Weekly summary for the engineering team".into();}
                "interval-dark"|"interval-error"=>{
                    d.trigger=Trigger::Interval;
                    d.minutes=if state=="interval-error"{"10081"}else{"60"}.into();
                }
                "zone-error"=>d.zone="GMT+8".into(),
                "range"|"corrected"=>d.cron="80 9 * * 1-5".into(),
                "title-error"=>d.title="{{unrecognized}}".into(),
                "agent"=>{},
                _=>unreachable!()
            }
            if state.ends_with("-error")||matches!(state,"range"|"corrected"){
                self.service_action(Action::SaveTask,cx);
                assert!(self.services.error.is_some());
            }
            if state=="corrected"{
                self.service_action(Action::Focus(Field::Cron),cx);
                assert!(self.server_key(&gpui::Keystroke::parse("ctrl-a").unwrap(),cx));
                self.services.insert("@weekly");
                assert!(self.services.error.is_none());
                let fields=self.services.draft.as_ref().unwrap().fields(Language::English).unwrap();
                assert_eq!(fields["trigger"]["cron"]["expression"],"@weekly");
            }
            if state!="agent" {
                self.services.task_scroll.set_offset(gpui::point(px(0.),px(-178.)));
                self.services.reveal_field.set(None);
            }
        }
        if let Some(state)=name.strip_prefix("settings-schedules-defaults-") {
            use schedules::Picker;
            self.services.options.chats = feishu::chats(&json!({"chats":[
                {"chat_id":"oc_engineering","name":"Engineering"},
                {"chat_id":"oc_review","name":"Daily review"}
            ]}));
            if matches!(state,"group"|"menu"|"long"|"unknown") {
                self.services.open_task_menu(Picker::DefaultMode,Default::default());
                for key in ["end","enter"] {self.services.task_menu_key(key);}
                assert!(self.services.defaults.as_ref().unwrap().group);
                self.services.open_task_menu(Picker::Group,Default::default());
                for key in ["home","down","enter"] {self.services.task_menu_key(key);}
                assert_eq!(self.services.defaults.as_ref().unwrap().target,"oc_review");
                if state == "menu" {
                    // Exercise paging with duplicate names while leaving the
                    // persisted draft and its checkmark on Daily review.
                    self.services.options.chats.extend((0..22).map(|i| Chat {
                        id: format!("oc_weekly_{i}"),
                        name: "Weekly review".into(),
                    }));
                }
                if state=="long" {
                    self.services.options.chats[1].name="Engineering, product and customer support · Daily review for the release team".into();
                } else if state=="unknown" {
                    self.services.defaults.as_mut().unwrap().target="oc_new".into();
                }
            }
            if matches!(state,"dirty"|"reset"|"invalid"|"title"|"saved") {
                self.service_action(Action::Dedicated,cx);
                let d=self.services.defaults.as_mut().unwrap();
                d.idle="0".into();
                d.limit="1.5".into();
                d.workspace="Daily review".into();
                if state=="saved" {
                    self.service_action(Action::Patch(json!({"schedule":{"calendar_auto_update":false}})),cx);
                    assert_eq!(self.services.defaults.as_ref().unwrap().limit,"1.5");
                    self.service_action(Action::DefaultsApply,cx);
                    let current=&self.services.bot().unwrap().schedule;
                    assert_eq!(current["calendar_auto_update"],false);
                    assert_eq!(current["workspace_name"],"Daily review");
                    assert_eq!(current["max_run_hours"],1.5);
                    assert!(!self.services.defaults.as_ref().unwrap().dirty(&Defaults::read(current,Language::English),Language::English));
                } else if state=="reset" {
                    self.service_action(Action::DefaultsReset,cx);
                    assert!(!self.services.defaults.as_ref().unwrap().dedicated);
                } else if state=="invalid" {
                    d.limit="0".into();
                    self.service_action(Action::DefaultsApply,cx);
                    assert_eq!(self.services.defaults_error.as_deref(),Some("Max run hours must be a positive number."));
                } else if state=="title" {
                    d.title="{{tomorrow}}".into();
                }
            }
            let report=self.services.report.as_mut().unwrap();
            let model=report.schedule.as_mut().unwrap();
            if state=="failed-zh" {
                model.auto_update=Some(json!({"outcome":"validation_failed","coverage_end":"2026-12-31","detail":"日历文件校验失败，继续使用现有版本。"}));
            }
            if state=="disabled-dark" {
                report.bot.as_mut().unwrap().schedule=json!({"calendar_auto_update":false});
                model.auto_update=Some(json!({"outcome":"disabled","detail":"Automatic work calendar updates are disabled."}));
            }
            if state=="checking" {self.services.calendar_check=Some(Instant::now());}
            if matches!(state,"group"|"menu"|"unknown"|"long") {
                self.services.scroll.set_offset(gpui::point(px(0.),px(-300.)));
            } else {
                self.services.scroll.scroll_to_bottom();
            }
            eprintln!("Schedule defaults {state} ready");
        }
        if name == "settings-schedules-chinese" {
            eprintln!("Server pages: navigation, masked credentials, QR, paused, connected, task editor, deletion prompt, offline and localization");
        }
    }
}

#[cfg(test)]
mod relay_keyboard {
    use super::*;
    #[test]
    fn service_links_follow_the_hosting_window_and_origin() {
        use SettingsTab::*;
        for standalone in [false, true] {
            assert_eq!(ServiceLink::Feishu.route(standalone), (Integrations, Some("feishu-bridge")));
            assert_eq!(ServiceLink::Schedules.route(standalone), (Schedules, None));
            assert_eq!(ServiceLink::FeishuRelay.route(standalone), (RemoteHosts, Some("remote-hosts-relay")));
        }
        assert_eq!(ServiceLink::WebRelay.route(false), (RemoteHosts, None));
        assert_eq!(ServiceLink::WebRelay.route(true), (RemoteHosts, Some("remote-hosts-relay")));
    }

    use crate::host_settings::HostSettings;
    #[test]
    fn tray_navigation_preserves_unapplied_relay_and_schedule_edits_after_blur() {
        let mut s = State::default();
        let lang = Language::English;
        let config: HostSettings = serde_json::from_value(json!({
            "config":{"node_name":"studio"}, "effective":{}
        })).unwrap();
        s.hosts.accept(config, false);
        assert!(s.can_navigate_externally(lang));
        s.hosts.draft.node_name = "edited".into();
        s.blur();
        assert!(!s.can_navigate_externally(lang));
        s.hosts.draft.node_name = "studio".into();
        s.report = Some(Report::empty());
        s.reset_defaults(lang);
        assert!(s.can_navigate_externally(lang));
        s.defaults.as_mut().unwrap().title = "edited".into();
        s.blur();
        assert!(!s.can_navigate_externally(lang));
        s.reset_defaults(lang);
        assert!(s.can_navigate_externally(lang));
    }

    #[test]
    fn relay_apply_has_one_enabled_state_for_click_and_return() {
        let mut page = State::default();
        let report = serde_json::from_value(json!({
            "config": {"node_name":"current"}, "effective":{}, "overridden":[]
        })).unwrap();
        page.hosts.accept(report, false);
        let apply = Action::Host(HostAction::Apply);
        assert!(!page.allows_action(&apply));
        page.hosts.draft.node_name = "edited".into();
        assert!(page.allows_action(&apply));
        page.hosts.applying = Some(Instant::now());
        assert!(!page.allows_action(&apply));
        page.hosts.applying = None;
        page.loading = true;
        assert!(!page.allows_action(&apply));
        page.loading = false;
        page.hosts.draft.node_name = "current".into();
        assert!(!page.allows_action(&apply));
    }

    #[test]
    fn refresh_preserves_edits_except_when_a_field_becomes_locked() {
        let mut page = State::default();
        let report = |overridden: Vec<&str>| {
            serde_json::from_value(json!({
                "config":{"node_name":"current"}, "effective":{}, "overridden":overridden
            }))
            .unwrap()
        };
        page.hosts.accept(report(vec![]), false);
        let h = &mut page.hosts;
        h.draft.relay_enabled = true;
        h.draft.relay_url = "https://draft.example".into();
        h.draft.relay_auth_token = "draft".into();
        h.draft.node_name = "edited".into();
        h.accept(report(vec!["relay_url", "relay_auth_token"]), false);
        assert!(!h.draft.relay_enabled);
        assert!(h.draft.relay_url.is_empty() && h.draft.relay_auth_token.is_empty());
        assert_eq!(h.draft.node_name, "edited");
        h.accept(report(vec!["node_name"]), false);
        assert_eq!(h.draft.node_name, "current");
    }
    #[test]
    fn tab_order_respects_all_eight_override_combinations() {
        let fields = [
            (Field::RelayAddress, "relay_url"),
            (Field::RelayToken, "relay_auth_token"),
            (Field::RelayName, "node_name"),
        ];
        for mask in 0..8 {
            let mut page = State::default();
            let mut report: HostSettings =
                serde_json::from_value(json!({"config":{}, "effective":{}})).unwrap();
            let mut enabled = Vec::new();
            for (i, (f, name)) in fields.iter().enumerate() {
                if mask & (1 << i) != 0 {
                    report.overridden.push(name.to_string());
                } else {
                    enabled.push(*f);
                }
            }
            page.hosts.accept(report, false);
            for (field, _) in fields {
                page.focus = Some(field);
                assert_eq!(page.active_line().is_some(), enabled.contains(&field));
            }
            for backwards in [false, true] {
                page.blur();
                page.next_field(backwards);
                if enabled.is_empty() {
                    assert!(page.focus.is_none());
                    continue;
                }
                let mut order = enabled.clone();
                if backwards {
                    order.reverse();
                }
                for &f in order.iter().cycle().take(order.len() + 1) {
                    assert_eq!(page.focus, Some(f));
                    page.next_field(backwards);
                }
            }
            page.blur();
            page.loading = true;
            page.next_field(false);
            assert!(page.focus.is_none());
        }
    }
}

#[test]
fn settings_targets_wait_for_real_rows_before_resolving_optional_sections() {
    use SettingsTab::{Integrations, RemoteHosts, Schedules};
    let mut s = State::default();
    assert_eq!(s.scroll_target(Integrations, "session-naming"), None);
    assert_eq!(s.scroll_target(RemoteHosts, "remote-hosts-relay"), None);
    s.report = Some(Report::empty());
    s.start_page_request(true);
    assert_eq!(s.scroll_target(Integrations, "web-shell"), None);
    assert_eq!(s.scroll_target(Integrations, "session-naming"), None);
    assert!(s.finish_page_request(s.generation));
    assert_eq!(s.scroll_target(Integrations, "web-shell"), Some("web-shell"));
    assert_eq!(s.scroll_target(Integrations, "session-naming"), Some("coding-agents"));
    assert_eq!(s.scroll_target(Schedules, "feishu-schedule-defaults"), Some("feishu-scheduled-tasks"));
    s.open_advanced();
    for id in ["feishu-target-chat-id", "feishu-card-footer-extension"] {
        assert_eq!(s.scroll_target(Integrations, id), Some("feishu-bridge"));
    }
    let report = s.report.as_mut().unwrap();
    report.agents.as_mut().unwrap().harnesses[0].items.push(IntegrationItem {
        kind: "hook".into(), state: "current".into(),
    });
    report.bot.as_mut().unwrap().availability = Availability::Enabled;
    assert_eq!(s.scroll_target(Integrations, "session-naming"), Some("session-naming"));
    for id in ["feishu-target-chat-id", "feishu-card-footer-extension"] {
        assert_eq!(s.scroll_target(Integrations, id), Some(id));
    }
    s.disconnected();
    assert_eq!(s.scroll_target(Integrations, "session-naming"), None);
}

#[cfg(test)]
mod settings_refresh {
    use super::*;

    #[test]
    fn closing_settings_keeps_rows_only_for_the_same_live_connection() {
        let mut state = State { report: Some(Report::empty()), ..Default::default() };
        state.accept_web(Web {
            enabled: true,
            url: Some("https://example.test/#fixture".into()),
            display_url: Some("example.test".into()),
            ..Default::default()
        }, false);
        state.reset_defaults(Language::English);
        state.defaults.as_mut().unwrap().title = "Discarded draft".into();
        state.close_window(true);
        assert!(state.web().unwrap().enabled && state.web().unwrap().url.is_none());
        assert!(!state.allows_action(&Action::Copy));
        assert!(state.loaded.is_none() && state.defaults.is_none() && state.saved_defaults.is_none());
        state.reset_defaults(Language::English);
        assert_eq!(state.defaults.unwrap().title, Defaults::TEMPLATE);
        let mut state = State { report: Some(Report::empty()), ..Default::default() };
        state.close_window(false);
        assert!(state.report.is_none());
        state.report = Some(Report::empty());
        state.close_window(true);
        state.disconnected();
        assert!(state.report.is_none());
    }

    #[test]
    fn changes_in_flight_invalidate_only_the_affected_snapshot() {
        let mut state = State::default();
        let config = state.read_revision("server.get_config");
        let report = state.read_revision("");
        state.changed("feishu_routes");
        assert_eq!(state.read_revision(""), report);
        state.changed("feishu_schedules");
        assert_ne!(state.read_revision(""), report);
        assert_eq!(state.read_revision("server.get_config"), config);
        let report = state.read_revision("");
        state.changed("relay");
        assert_ne!(state.read_revision("server.get_config"), config);
        assert_ne!(state.read_revision(""), report);
        assert!(state.hosts_changed);
    }

    #[test]
    fn acknowledged_write_cannot_consume_a_pending_refresh() {
        let mut state = State::default();
        let revision = state.report_revision;
        state.start_page_request(false);
        state.changed("agent_integrations");
        assert!(state.finish_page_request(state.generation));
        state.accept_report(Report::empty(), revision, state.web_revision);
        assert!(state.report.is_some() && !state.loading && state.loaded.is_none());
        state.accept_report(Report::empty(), state.report_revision, state.web_revision);
        assert!(state.loaded.is_some());
    }

    #[test]
    fn refresh_merges_external_defaults_without_overwriting_unapplied_text() {
        let mut state = State { report: Some(Report::empty()), ..Default::default() };
        let lang = Language::English;
        state.reset_defaults(lang);
        state.defaults.as_mut().unwrap().title = "My draft".into();
        state.focus = Some(Field::DefaultZone);
        state.report.as_mut().unwrap().bot.as_mut().unwrap().schedule = json!({
            "default_title_template":"External", "max_run_hours":7,
            "default_time_zone":"Asia/Singapore", "default_target":"oc_external",
            "use_dedicated_workspace":true, "workspace_name":"Jobs"
        });
        state.sync_defaults(lang, false);
        let draft = state.defaults.as_ref().unwrap();
        assert_eq!(draft.title, "My draft");
        assert_eq!(draft.zone, "");
        assert_eq!(draft.limit, "7");
        assert!(draft.group && draft.target == "oc_external");
        assert!(draft.dedicated && draft.workspace == "Jobs");
        assert!(draft.dirty(state.saved_defaults.as_ref().unwrap(), lang));
        state.focus = None;
        state.sync_defaults(lang, true);
        assert_eq!(state.defaults, state.saved_defaults);
        assert_eq!(state.defaults.unwrap().zone, "Asia/Singapore");
    }
}

#[test]
fn revisiting_server_pages_invalidates_fresh_reports_and_ignores_late_reads() {
    let mut s = State {
        loaded: Some(Instant::now()),
        report: Some(Report::empty()),
        ..Default::default()
    };
    s.start_page_request(true);
    let old = s.generation;
    s.leave();
    assert!(s.loaded.is_none() && s.report.is_some());
    assert!(!s.loading && !s.loading_read);
    s.start_page_request(true);
    assert!(!s.accepts_reply(old, s.connection_epoch, true));
    assert!(s.accepts_reply(s.generation, s.connection_epoch, true));
    assert!(s.loading && s.loading_read);
    assert!(s.finish_page_request(s.generation));
    assert!(!s.loading);
}

#[test]
fn leaving_a_page_still_waits_for_acknowledgement_of_a_write() {
    let mut s = State::default();
    s.start_page_request(false);
    let old = s.generation;
    s.leave();
    assert!(s.loading && !s.loading_read);
    assert!(s.accepts_reply(old, s.connection_epoch, false));
    assert!(!s.finish_page_request(old));
    assert!(!s.loading && s.loaded.is_none());
}

#[test]
fn initial_agent_read_shows_progress_without_starting_an_install() {
    let mut s = State { loading: true, ..Default::default() };
    assert!(s.agent_progress().is_some());
    assert_eq!(s.agent_progress(), s.agent_progress());
    assert!(!s.allows_action(&Action::ToggleAgents(true)));
    assert!(s.allows_action(&Action::ClearNaming(true)));
    assert!(s.installing_agents.is_none());
    s.report = Some(Report::empty());
    assert!(s.agent_progress().is_none());
    s.loading = false;
    assert!(s.allows_action(&Action::ToggleAgents(true)));
    assert!(s.begin_agent_change("agent.integrations.install"));
    assert_eq!(s.agent_progress(), s.installing_agents);
}

#[test]
fn unsupported_agents_hide_actions_and_redirect_missing_search_rows() {
    let mut s = State::default();
    s.request_agent_install();
    let mut report = Report::empty();
    report.agent_launch = false;
    s.report = Some(report);
    assert!(!s.take_agent_install());
    for action in [Action::ToggleAgents(true), Action::ToggleAgents(false),
                   Action::Naming(true), Action::ClearNaming(true),
                   Action::Focus(Field::TabTemplate), Action::ResetTemplate] {
        assert!(!s.allows_action(&action));
    }
    for target in ["session-naming", "session-clear-tab-naming"] {
        assert_eq!(s.scroll_target(SettingsTab::Integrations, target), Some("coding-agents"));
    }
    assert!(s.allows_action(&Action::Register));
    s.report = Some(Report::empty());
    assert!(!s.take_agent_install(), "an earlier command must not install after reconnect");
    assert!(s.allows_action(&Action::ToggleAgents(true)));
    assert_eq!(s.scroll_target(SettingsTab::Integrations, "session-clear-tab-naming"),
               Some("session-clear-tab-naming"));
}

#[test]
fn agent_read_error_preserves_the_local_template_only() {
    let mut report = Report::empty();
    report.agents = Err(anyhow::anyhow!("fixture read failure"));
    let s = State { report: Some(report), ..Default::default() };
    assert!(!s.allows_action(&Action::ToggleAgents(true)));
    assert!(!s.allows_action(&Action::Naming(true)));
    assert!(s.allows_action(&Action::ClearNaming(true)));
    assert!(s.allows_action(&Action::Focus(Field::TabTemplate)));
    assert_eq!(s.scroll_target(SettingsTab::Integrations, "session-clear-tab-naming"),
               Some("session-clear-tab-naming"));
    assert_eq!(s.scroll_target(SettingsTab::Integrations, "session-naming"),
               Some("coding-agents"));
}

#[test]
fn agent_install_waits_for_refresh_and_is_scoped_to_integrations() {
    let mut s = State::default();
    assert!(!s.take_agent_install());
    s.loading = true;
    s.request_agent_install();
    s.request_agent_install();
    assert!(!s.take_agent_install());
    s.loading = false;
    assert!(!s.take_agent_install());
    s.report = Some(Report::empty());
    assert!(s.take_agent_install());
    assert!(!s.take_agent_install());
    s.installing_agents = Some(Instant::now());
    s.request_agent_install();
    s.installing_agents = None;
    assert!(!s.take_agent_install());
    s.request_agent_install();
    s.leave();
    assert!(!s.take_agent_install());
}

#[cfg(test)]
mod form_input {
    use super::*;

    #[test]
    fn manual_selection_ime_and_masked_history_are_separate() {
        let mut page = State { manual: true, focus: Some(Field::AppId), ..State::default() };
        page.insert("cli_🖥box");
        let (line, id, secret) = page.active_line().unwrap();
        assert!(!secret && line.can_undo());
        line.mark(id, Some(4..6), "电脑", Some(1..1));
        assert_eq!(line.marked(id), Some(4..6));
        assert_eq!(id, "cli_🖥box");
        page.insert("电脑");
        assert_eq!(page.app_id, "cli_电脑box");
        page.next_field(false);
        page.reveal_draft = true;
        page.insert("密钥");
        let (line, value, secret) = page.active_line().unwrap();
        assert!(secret && !line.can_undo() && !line.can_redo());
        line.mark(value, None, "新", None);
        page.next_field(true);
        let (line, id, _) = page.active_line().unwrap();
        assert_eq!(line.selected(id), 0..id.len());
        page.next_field(false);
        let (line, value, _) = page.active_line().unwrap();
        assert_eq!(line.marked(value), None);
        page.blur();
        assert!(!page.reveal_draft);
        page.leave();
        assert!(page.secret.is_empty());
        assert!(!page.form_lines[Field::AppId as usize].can_undo());
    }

    #[test]
    fn deactivation_preserves_the_task_selection_but_ends_composition() {
        let mut page = State {
            draft: Some(TaskDraft::read(&json!({"name":"Daily", "prompt":"Old"}), "codex")),
            focus: Some(Field::Title),
            ..State::default()
        };
        page.next_field(false);
        let (line, text, _) = page.active_line().unwrap();
        assert_eq!(line.selected(text), 0..3);
        line.mark(text, None, "临时", None);
        page.deactivate();
        assert_eq!(page.focus, Some(Field::Prompt));
        let (line, text, _) = page.active_line().unwrap();
        assert!(line.marked(text).is_none());
        assert_eq!(line.selected(text), 0..3);
        page.insert("After switch");
        assert_eq!(page.draft.as_ref().unwrap().prompt, "After switch");
        page.leave();
        assert!(page.focus.is_none());

        page.focus = Some(Field::Secret);
        page.reveal_draft = true;
        page.deactivate();
        assert!(page.focus.is_none() && !page.reveal_draft);
    }

    #[test]
    fn schedule_defaults_and_multiline_prompt_keep_distinct_selections() {
        let mut page = State {
            defaults: Some(Defaults::read(&Value::Null,Language::English)),
            focus: Some(Field::DefaultTarget),
            ..State::default()
        };
        page.next_field(false);
        assert_eq!(page.focus, Some(Field::DefaultTitle));
        page.insert("Daily summary");
        assert!(page.commit_line(Some(0..5), "每周"));
        assert_eq!(page.defaults.as_ref().unwrap().title, "每周 summary");
        page.reset_defaults(Language::English);
        assert!(!page.form_lines[Field::DefaultTitle as usize].can_undo());
        page.draft = Some(TaskDraft::read(&json!({"name":"Daily", "prompt":"Old"}), "codex"));
        page.focus = Some(Field::Name);
        assert!(page.commit_line(Some(0..1), "d"));
        page.focus = Some(Field::Title);
        page.next_field(false);
        assert!(page.focus == Some(Field::Prompt) && page.active_line().is_some());
        page.insert("甲\n乙");
        let task = page.draft.as_ref().unwrap();
        assert_eq!(task.name, "daily");
        assert_eq!(task.prompt, "甲\n乙");
        page.next_field(false);
        assert_eq!(page.focus, Some(Field::Script));
        page.insert("first\r\nsecond");
        page.next_field(false);
        assert_eq!(page.focus, Some(Field::TaskIdle));
        let task = page.draft.as_mut().unwrap();
        assert_eq!(task.script, "first\nsecond");
        task.notify = true;
        page.focus = Some(Field::Script);
        page.next_field(false);
        assert_eq!(page.focus, Some(Field::Name));
        page.next_field(false);
        assert_eq!(page.focus, Some(Field::Cron));
    }
}
