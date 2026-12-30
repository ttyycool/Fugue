//! Agent Commands is a detail page of Integrations, shared with the tray window.
use super::*;
use crate::server_settings::commands::{self, Check, Draft, Item, Registry, AGENTS};
use Field::{CommandFolder, CommandName, CommandText};
#[cfg(all(windows, feature = "visual-tests"))]
mod fixture;
mod view;

#[derive(Clone)]
pub(super) enum Edit {
    New,
    Change(String),
    Remove(String),
    Confirm,
    Cancel,
    Save,
    Check,
    CheckRow(String),
    Collapse,
    Pick(usize),
    UseFolder,
    Menu,
}

enum Sheet {
    Form(Draft),
    Remove(Item),
}

enum Request {
    Check(String),
    CheckRow(Item, u64),
    Fill(Item, Check),
    Save,
    Remove(String),
}

#[derive(Default)]
pub(super) struct Page {
    sheet: Option<Sheet>,
    closing: bool,
    progress: f32,
    transition: Option<(Instant, f32)>,
    pub(super) menu: Option<usize>,
    pending: Option<Request>,
    opened: Option<String>,
    checks: std::collections::HashMap<String, (Item, Check)>,
}

impl Page {
    pub(super) fn visible(&self) -> bool {
        self.sheet.is_some()
    }
    pub(super) fn editable(&self) -> bool {
        !self.closing
            && !matches!(self.pending, Some(Request::Save))
            && matches!(self.sheet, Some(Sheet::Form(_)))
    }
    fn draft(&self) -> Option<&Draft> {
        match &self.sheet {
            Some(Sheet::Form(d)) => Some(d),
            _ => None,
        }
    }
    pub(super) fn draft_mut(&mut self) -> Option<&mut Draft> {
        if !self.editable() {
            return None;
        }
        match &mut self.sheet {
            Some(Sheet::Form(d)) => Some(d),
            _ => None,
        }
    }
    fn open(&mut self, sheet: Sheet) {
        self.sheet = Some(sheet);
        self.closing = false;
        self.transition = Some((Instant::now(), self.progress));
    }
    fn close(&mut self) {
        self.menu = None;
        self.closing = true;
        self.transition = Some((Instant::now(), self.progress));
    }
    pub(super) fn animate(&mut self, w: &Window, now: Instant, animate: bool) {
        if self.sheet.is_none() {
            return;
        }
        if integrations::disclosure(
            &mut self.transition,
            &mut self.progress,
            !self.closing,
            160,
            now,
            animate,
        ) {
            w.request_animation_frame();
        }
        if self.closing && self.progress == 0. {
            self.sheet = None;
            self.closing = false;
        }
    }
    pub(super) fn leave(&mut self) {
        *self = Self {
            checks: std::mem::take(&mut self.checks),
            ..Default::default()
        };
    }
    pub(super) fn disconnected(&mut self) {
        self.checks.clear();
        self.opened = None;
        self.pending = None;
        self.menu = None;
    }
}

const FIELDS: [Field; 3] = [CommandText, CommandName, CommandFolder];

impl State {
    fn registry(&self) -> Option<&Registry> {
        self.report.as_ref()?.commands.as_ref().ok()?.as_ref()
    }

    pub(super) fn command_enabled(&self, edit: &Edit) -> bool {
        let page = &self.commands;
        if self.unavailable() || page.closing {
            return false;
        }
        if matches!(edit, Edit::Cancel) {
            return page.visible()
                && !matches!(page.pending, Some(Request::Save | Request::Remove(_)));
        }
        let Some(list) = self.registry() else {
            return false;
        };
        if self.loading || page.pending.is_some() {
            return false;
        }
        match edit {
            Edit::Save => page.draft().is_some_and(|d| d.can_save(list)),
            Edit::Check => page.draft().is_some_and(|d| !d.command.trim().is_empty()),
            Edit::Confirm => {
                matches!(&page.sheet,Some(Sheet::Remove(i)) if list.get(&i.id)==Some(i))
            }
            Edit::New | Edit::Collapse => !page.visible(),
            Edit::CheckRow(id) | Edit::Remove(id) | Edit::Change(id) => {
                !page.visible() && list.get(id).is_some()
            }
            Edit::UseFolder => page
                .draft()
                .is_some_and(|d| d.check.as_ref().is_some_and(|c| c.config_dir.is_some())),
            Edit::Pick(i) => page.menu.is_some() && *i < AGENTS.len(),
            Edit::Menu => page.editable(),
            Edit::Cancel => false,
        }
    }
    pub(super) fn command_edited(&mut self, field: Field) {
        let Some(d) = self.commands.draft_mut() else {
            return;
        };
        d.problem = None;
        if field == CommandText {
            let clear = d.folder_read;
            d.command_changed();
            if clear {
                self.form_lines[CommandFolder as usize] = Default::default();
            }
        } else if field == CommandFolder {
            d.folder_read = false;
        }
    }

    fn command_focus(&mut self, key: Field) {
        self.blur_line();
        self.commands.menu = None;
        self.focus = Some(key);
        if let Some((line, value, _)) = self.active_line() {
            line.focus(value, false);
        }
    }

    fn dismiss_command(&mut self) {
        self.blur_line();
        self.focus = None;
        self.commands.close();
    }

    // Called only for replies in the current page generation and connection.
    pub(super) fn command_reply(
        &mut self,
        result: Result<Value, String>,
        lang: Language,
    ) -> Option<Value> {
        let request = self.commands.pending.take()?;
        if let Request::Check(asked) = &request {
            if !self
                .commands
                .draft_mut()
                .is_some_and(|d| d.command == *asked)
            {
                return None;
            }
        }
        let answer = match result {
            Ok(v) => v,
            Err(e) => {
                let message = commands::problem(&e, lang);
                if let Some(d) = self.commands.draft_mut() {
                    d.problem = Some(message);
                } else {
                    self.error = Some(message);
                }
                return None;
            }
        };
        match request {
            Request::Check(_) => {
                let d = self.commands.draft_mut()?;
                if let Ok(found) = serde_json::from_value(answer) {
                    let fill = d.folder.trim().is_empty();
                    d.accept_check(found);
                    if fill {
                        self.form_lines[CommandFolder as usize] = Default::default();
                    }
                } else {
                    d.problem = Some(lang.text("Invalid response").into());
                }
            }
            Request::CheckRow(item, revision) => {
                if revision != self.report_revision || self.registry()?.get(&item.id) != Some(&item)
                {
                    return None;
                }
                let Ok(check) = serde_json::from_value::<Check>(answer) else {
                    self.error = Some(lang.text("Invalid response").into());
                    return None;
                };
                self.commands.opened = Some(item.id.clone());
                self.commands
                    .checks
                    .insert(item.id.clone(), (item.clone(), check.clone()));
                if item.config_dir.is_none()
                    && check.agent.as_ref().is_none_or(|a| a == &item.agent)
                {
                    if let Some(dir) = check.config_dir.as_ref().filter(|d| !d.is_empty()) {
                        let patch = json!({"id":item.id,"config_dir":dir,"config_dir_read":true});
                        self.commands.pending = Some(Request::Fill(item, check));
                        return Some(patch);
                    }
                }
            }
            Request::Remove(id) => {
                if answer["ok"] != true {
                    self.error = Some(lang.text("Invalid response").into());
                    return None;
                }
                if let Some(list) = self.report.as_mut()?.commands.as_mut().ok()?.as_mut() {
                    list.commands.retain(|item| item.id != id);
                }
                self.commands.checks.remove(&id);
                self.dismiss_command();
                self.loaded = None;
            }
            Request::Save | Request::Fill(..) => {
                let Ok(item) = serde_json::from_value::<Item>(answer["command"].clone()) else {
                    self.error = Some(lang.text("Invalid response").into());
                    self.loaded = None;
                    return None;
                };
                let check = match request {
                    Request::Fill(previous, check)
                        if previous.id == item.id && item.command == previous.command =>
                    {
                        Some(check)
                    }
                    Request::Save => {
                        let c = self.commands.draft().and_then(|d| d.check.clone());
                        self.dismiss_command();
                        c
                    }
                    _ => None,
                };
                self.commands.checks.remove(&item.id);
                if let Some(c) = check {
                    self.commands
                        .checks
                        .insert(item.id.clone(), (item.clone(), c));
                }
                if let Some(list) = self.report.as_mut()?.commands.as_mut().ok()?.as_mut() {
                    if let Some(old) = list.commands.iter_mut().find(|i| i.id == item.id) {
                        *old = item;
                    } else {
                        list.commands.push(item);
                    }
                }
                self.loaded = None;
            }
        }
        None
    }
}

impl FugueWorkspace {
    pub(super) fn command_action(&mut self, action: Edit, cx: &mut Context<Self>) {
        if self.settings_page != SettingsTab::AgentCommands
            || !self.services.command_enabled(&action)
        {
            return;
        }
        let s = &mut self.services;
        s.error = None;
        let (method, params, request) = match action {
            Edit::New | Edit::Change(_) => {
                let draft = if let Edit::Change(id) = &action {
                    Draft::edit(s.registry().unwrap().get(id).unwrap())
                } else {
                    Draft::default()
                };
                self.search.blur();
                s.commands.open(Sheet::Form(draft));
                for key in FIELDS {
                    s.form_lines[key as usize] = Default::default();
                }
                s.command_focus(CommandText);
                return;
            }
            Edit::Remove(id) => {
                let item = s.registry().unwrap().get(&id).unwrap().clone();
                s.commands.open(Sheet::Remove(item));
                return;
            }
            Edit::Cancel => {
                s.dismiss_command();
                return;
            }
            Edit::Collapse => {
                s.commands.opened = None;
                return;
            }
            Edit::Confirm => {
                let Some(Sheet::Remove(item)) = &s.commands.sheet else {
                    return;
                };
                (
                    "agent.commands.remove",
                    json!({"id":item.id}),
                    Request::Remove(item.id.clone()),
                )
            }
            Edit::Menu => {
                s.commands.menu = if s.commands.menu.is_some() {
                    None
                } else {
                    Some(
                        AGENTS
                            .iter()
                            .position(|a| s.commands.draft().is_some_and(|d| d.agent == a.0))
                            .unwrap_or(0),
                    )
                };
                return;
            }
            Edit::Pick(i) => {
                s.commands.menu = None;
                let d = s.commands.draft_mut().unwrap();
                d.agent = AGENTS[i].0.into();
                d.problem = None;
                return;
            }
            Edit::UseFolder => {
                let d = s.commands.draft_mut().unwrap();
                d.folder = d.check.as_ref().unwrap().config_dir.clone().unwrap();
                d.folder_read = true;
                s.form_lines[CommandFolder as usize] = Default::default();
                return;
            }
            Edit::Save | Edit::Check => {
                s.commands.menu = None;
                let d = s.commands.draft_mut().unwrap();
                d.problem = None;
                if matches!(action, Edit::Check) {
                    (
                        "agent.commands.check",
                        d.params(true),
                        Request::Check(d.command.clone()),
                    )
                } else {
                    (
                        if d.original.is_none() {
                            "agent.commands.add"
                        } else {
                            "agent.commands.update"
                        },
                        d.params(false),
                        Request::Save,
                    )
                }
            }
            Edit::CheckRow(id) => {
                let item = s.registry().unwrap().get(&id).unwrap().clone();
                (
                    "agent.commands.check",
                    json!({"id":id}),
                    Request::CheckRow(item, s.report_revision),
                )
            }
        };
        s.commands.pending = Some(request);
        self.server_request(method, params, cx);
    }

    pub(super) fn command_key(&mut self, key: &gpui::Keystroke, cx: &mut Context<Self>) -> bool {
        if self.services.commands.closing {
            return true;
        }
        let action = if let Some(i) = self.services.commands.menu {
            match key.key.as_str() {
                "escape" | "tab" => Some(Edit::Menu),
                "enter" | "space" => Some(Edit::Pick(i)),
                "up" | "down" => {
                    self.services.commands.menu = Some(
                        (i + if key.key == "up" { AGENTS.len() - 1 } else { 1 }) % AGENTS.len(),
                    );
                    None
                }
                _ => None,
            }
        } else if key.key == "escape" {
            Some(Edit::Cancel)
        } else if self.services.commands.draft().is_none() {
            None
        } else if key.key == "enter" {
            Some(Edit::Save)
        } else if key.key == "tab" {
            let s = &mut self.services;
            let next = match s
                .focus
                .and_then(|key| FIELDS.iter().position(|f| *f == key))
            {
                Some(i) => (i + if key.modifiers.shift { 2 } else { 1 }) % 3,
                None => {
                    if key.modifiers.shift {
                        2
                    } else {
                        0
                    }
                }
            };
            s.command_focus(FIELDS[next]);
            None
        } else {
            self.service_text_key(key, cx);
            None
        };
        if let Some(edit) = action {
            self.service_action(Action::Command(edit), cx);
        }
        cx.notify();
        true
    }
}
#[cfg(test)]
mod tests {
    use super::*;

    fn registry() -> State {
        let mut state = State::default();
        let mut report = Report::empty();
        report.commands = Ok(Some(Registry {
            commands: vec![Item {
                id: "work".into(),
                agent: "claude".into(),
                command: "claude-work".into(),
                ..Default::default()
            }],
            ..Default::default()
        }));
        state.report = Some(report);
        state
    }
    #[test]
    fn stale_checks_cannot_fill_another_command() {
        let mut state = registry();
        let old = state.registry().unwrap().get("work").unwrap().clone();
        let result = json!({"config_dir":"~/.demo","agent":"claude"});
        state.commands.pending = Some(Request::CheckRow(old.clone(), state.report_revision));
        state.changed("agent_commands");
        assert!(state
            .command_reply(Ok(result.clone()), Language::English)
            .is_none());
        assert!(state.commands.checks.is_empty());
        state.commands.open(Sheet::Form(Draft::edit(&old)));
        state.commands.pending = Some(Request::Check(old.command.clone()));
        state.commands.draft_mut().unwrap().command = "another".into();
        state.command_reply(Ok(result), Language::English);
        assert!(state.commands.draft().unwrap().folder.is_empty());
        assert!(state.commands.draft().unwrap().check.is_none());
    }
    #[test]
    fn row_check_fills_empty_folder_only_for_the_same_agent() {
        for (agent, fill) in [("codex", false), ("claude", true)] {
            let mut state = registry();
            let row = state.registry().unwrap().get("work").unwrap().clone();
            state.commands.pending = Some(Request::CheckRow(row, state.report_revision));
            let patch = state.command_reply(
                Ok(json!({"agent":agent,"config_dir":"~/.demo"})),
                Language::English,
            );
            assert_eq!(
                patch,
                fill.then(|| json!({"id":"work","config_dir":"~/.demo","config_dir_read":true}))
            );
        }
    }
}
