//! Searchable command subpages with a shared keyboard and mouse selection.
use super::*;
use std::collections::VecDeque;
use std::path::{Path, PathBuf};

#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) enum Page {
    Status(Status),
    Sound(Status),
    Directory(PathBuf),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Navigation {
    Move(isize),
    Complete,
    Submit,
}

pub(super) struct Choices {
    page: Page,
    origin: Option<(Uuid, Arc<TerminalPane>)>,
    host: Option<path_catalog::Host>,
    pub(super) query: String,
    pub(super) selected: usize,
    rows: Vec<Row>,
    listing: Option<Arc<()>>,
    revision: Uuid,
    error: Option<String>,
    pending: VecDeque<Navigation>,
}
struct Row {
    title: String,
    detail: String,
    checked: bool,
    action: Choice,
}
#[derive(Clone)]
enum Choice {
    Toggle(Status, Option<Channel>),
    Sounds(Status),
    Tone(Status, Tone),
    Directory(PathBuf, String),
}
impl Choices {
    fn new(page: Page, query: String) -> Self {
        Self {
            page,
            origin: None,
            host: None,
            query,
            selected: 0,
            listing: None,
            revision: Uuid::new_v4(),
            rows: vec![],
            error: None,
            pending: VecDeque::new(),
        }
    }
    // Relative queries follow the terminal's live working directory. Keep
    // the edit, but invalidate results, queued keys and presses for the old base.
    fn refresh_base(&mut self) -> bool {
        let (Page::Directory(base), Some((_, source))) = (&mut self.page, &self.origin) else {
            return false;
        };
        let current = source.cwd.lock().unwrap().clone();
        if base.as_os_str() == std::ffi::OsStr::new(&current) {
            return false;
        }
        *base = PathBuf::from(current);
        self.edit();
        true
    }

    pub(super) fn edit(&mut self) {
        self.revision = Uuid::new_v4();
        self.selected = 0;
        self.error = None;
        self.listing = None;
        self.pending.clear();
        self.rows.clear();
    }
    // Each Tab changes the list against which subsequent keys must resolve.
    // Coalesce arrows only within one visit and never replay input past Return.
    fn defer(&mut self, key: Navigation) {
        if !matches!(self.page, Page::Directory(_)) || self.error.is_some() {
            return;
        }
        match (self.pending.back_mut(), key) {
            (Some(Navigation::Submit), _) => {}
            (Some(Navigation::Move(delta)), Navigation::Move(step)) => *delta += step,
            _ => self.pending.push_back(key),
        }
    }

    fn next_navigation(&mut self) -> (usize, Option<Navigation>) {
        if self.rows.is_empty() {
            self.pending.clear();
            return (0, None);
        }
        let mut index = 0;
        while let Some(key) = self.pending.pop_front() {
            match key {
                Navigation::Move(delta) => index = self.step(delta),
                action => return (index, Some(action)),
            }
        }
        (index, None)
    }

    fn complete(&mut self) {
        let pending = std::mem::take(&mut self.pending);
        self.edit();
        self.pending = pending;
    }

    fn step(&mut self, delta: isize) -> usize {
        let count = self.rows.len();
        if count == 0 {
            self.defer(Navigation::Move(delta));
            return 0;
        }
        self.selected = (self.selected as isize + delta).rem_euclid(count as isize) as usize;
        if self.selected > 0 && matches!(self.page, Page::Directory(_)) {
            self.selected + 1
        } else {
            self.selected
        }
    }
}
fn with_separator(path: &Path) -> String {
    let mut text = path.to_string_lossy().into_owned();
    if !text.ends_with(['\\', '/']) {
        text.push(std::path::MAIN_SEPARATOR);
    }
    text
}
#[cfg(test)]
fn folders(base: &Path, query: &str) -> Vec<PathBuf> {
    let home = dirs::home_dir().unwrap_or_else(|| base.to_owned());
    super::path_catalog::scan(base, &home, query, &[], true, || false)
        .into_iter()
        .map(|e| e.path)
        .collect()
}

impl FugueWorkspace {
    pub(super) fn open_status(&mut self, status: Status, sound: bool) {
        self.filter_focused = false;
        self.palette_query.start_edit("");
        self.menu_scroll = gpui::ScrollHandle::new();
        let page = if sound {
            Page::Sound(status)
        } else {
            Page::Status(status)
        };
        self.overlay = ActiveOverlay::Choices(Choices::new(page, String::new()));
        self.refresh_status();
        if let ActiveOverlay::Choices(c) = &mut self.overlay {
            if sound {
                c.selected = c.rows.iter().position(|row| row.checked).unwrap_or(0);
                self.menu_scroll.scroll_to_item(c.selected);
            }
        }
    }
    fn refresh_status(&mut self) {
        let ActiveOverlay::Choices(c) = &mut self.overlay else {
            return;
        };
        let status = match c.page {
            Page::Status(s) | Page::Sound(s) => s,
            _ => return,
        };
        let policy = self.prefs.notifications.policy(status);
        let lang = self.prefs.language;
        let q = c.query.to_lowercase();
        let mut rows = vec![];
        let mut add = |name, detail: String, action| {
            let title = lang.text(name).to_string();
            if q.is_empty() || title.to_lowercase().contains(&q) || name.to_lowercase().contains(&q)
            {
                rows.push(Row {
                    title,
                    detail,
                    checked: matches!(action, Choice::Tone(_, tone) if tone == policy.tone),
                    action,
                });
            }
        };
        if matches!(c.page, Page::Sound(_)) {
            for tone in Tone::ALL {
                add(tone.label(), String::new(), Choice::Tone(status, tone));
            }
        } else {
            let value = |on| lang.text(if on { "On" } else { "Off" }).to_string();
            add(
                "Enable status",
                value(policy.enabled),
                Choice::Toggle(status, None),
            );
            for channel in Channel::ALL {
                add(
                    channel.label(),
                    value(policy.channels[channel as usize]),
                    Choice::Toggle(status, Some(channel)),
                );
            }
            if policy.channels[Channel::Sound as usize] {
                add(
                    "Sound",
                    lang.text(policy.tone.label()).into(),
                    Choice::Sounds(status),
                );
            }
        }
        c.rows = rows;
        c.revision = Uuid::new_v4();
        c.selected = c.selected.min(c.rows.len().saturating_sub(1));
        c.error = c
            .rows
            .is_empty()
            .then(|| lang.text("No matching options").to_string());
        c.listing = Some(Arc::new(()));
    }

    pub(super) fn can_open_directory(&self) -> bool {
        self.can_insert_path()
    }

    fn current_directory_source(&self) -> bool {
        let ActiveOverlay::Choices(c) = &self.overlay else {
            return true;
        };
        let Some((session, pane)) = &c.origin else {
            return true;
        };
        self.active_session().is_some_and(|s| {
            s.id == *session
                && s.focused_pane().is_some_and(|p| {
                    p.id == pane.id && p.shares_terminal(pane) && !p.exit.finished()
                })
                && match &c.host {
                    Some(host) => host.matches(s),
                    None => s.remote_host_id.is_none(),
                }
        })
    }

    pub(super) fn directory_open(&self) -> bool {
        matches!(&self.overlay, ActiveOverlay::Choices(c) if matches!(c.page, Page::Directory(_)))
    }

    pub(super) fn open_directory(&mut self) {
        let Some(pane) = self.focused_pane() else {
            return;
        };
        let Some(session) = self.active_session() else {
            return;
        };
        let host = path_catalog::Host::for_session(session);
        if session.remote_host_id.is_some() && host.is_none() {
            return;
        }
        let base = PathBuf::from(pane.cwd.lock().unwrap().as_str());
        let seed = match &host {
            Some(host) => host.seed(&base.to_string_lossy(), false),
            None => with_separator(&base),
        };
        let mut page = Choices::new(Page::Directory(base), seed.clone());
        page.origin = Some((session.id, pane));
        page.host = host;
        self.filter_focused = false;
        self.menu_scroll = gpui::ScrollHandle::new();
        self.palette_query.start_edit(&seed);
        self.palette_query.focus(&seed, false);
        self.overlay = ActiveOverlay::Choices(page);
    }

    // Never block the main thread on a large or network-backed folder.
    pub(super) fn update_choices(&mut self, cx: &mut Context<Self>) {
        if !self.current_directory_source() {
            self.palette_query.blur();
            self.overlay = ActiveOverlay::None;
            self.palette_return = None;
            return;
        }
        let ActiveOverlay::Choices(c) = &mut self.overlay else {
            return;
        };
        if c.refresh_base() {
            self.palette_transition.cancel_press();
            self.menu_scroll = gpui::ScrollHandle::new();
        }
        if c.listing.is_some() {
            return;
        }
        let Page::Directory(base) = c.page.clone() else {
            self.refresh_status();
            return;
        };
        let query = c.query.clone();
        let host = c.host.clone();
        // Any edit or dismissal drops the only strong reference. Even two
        // identical queries can belong to different visits to this page.
        let listing = Arc::new(());
        let request = Arc::downgrade(&listing);
        c.listing = Some(listing);
        self.menu_scroll.scroll_to_item(0);
        cx.spawn(async move |view, cx| {
            // Coalesce rapid edits before making a network request.
            if host.is_some() {
                cx.background_executor()
                    .timer(std::time::Duration::from_millis(35))
                    .await;
                if request.strong_count() == 0 {
                    return;
                }
            }
            let paths = cx
                .background_executor()
                .spawn({
                    let current = request.clone();
                    async move {
                        let cancelled = || current.strong_count() == 0;
                        if let Some(host) = host {
                            return host.scan(
                                &base.to_string_lossy(),
                                &query,
                                true,
                                false,
                                cancelled,
                            );
                        }
                        let home = dirs::home_dir().unwrap_or_else(|| base.clone());
                        Some(path_catalog::scan(
                            &base,
                            &home,
                            &query,
                            &[],
                            true,
                            cancelled,
                        ))
                    }
                })
                .await;
            let _ = view.update(cx, |this, cx| {
                if !this.current_directory_source() {
                    return;
                }
                let ActiveOverlay::Choices(c) = &mut this.overlay else {
                    return;
                };
                if request.upgrade().is_none() {
                    return;
                }
                if c.refresh_base() {
                    cx.notify();
                    return;
                }
                let Some(paths) = paths else {
                    c.pending.clear();
                    c.error = Some(
                        this.prefs
                            .language
                            .text("Cannot read this folder on the remote host.")
                            .into(),
                    );
                    cx.notify();
                    return;
                };
                c.rows = paths
                    .into_iter()
                    .map(|entry| Row {
                        title: entry.name,
                        checked: false,
                        detail: String::new(),
                        action: Choice::Directory(entry.path, entry.input),
                    })
                    .collect();
                if c.rows.is_empty() {
                    c.error = Some(this.prefs.language.text("No matching folders").into());
                }
                if this.palette_query.marked(&c.query).is_some() {
                    c.pending.clear();
                }
                let (index, action) = c.next_navigation();
                this.menu_scroll.scroll_to_item(index);
                let selected = c.selected;
                if let Some(action) = action {
                    this.apply_choice(selected, action == Navigation::Complete, cx);
                }
                cx.notify();
            });
        })
        .detach();
    }

    fn apply_choice(&mut self, i: usize, complete: bool, cx: &mut Context<Self>) {
        if !self.current_directory_source() {
            return;
        }
        let ActiveOverlay::Choices(c) = &mut self.overlay else {
            return;
        };
        if c.refresh_base() || self.palette_query.marked(&c.query).is_some() {
            cx.notify();
            return;
        }
        let Some(row) = c.rows.get(i) else {
            c.defer(if complete { Navigation::Complete } else { Navigation::Submit });
            return;
        };
        match row.action.clone() {
            Choice::Toggle(status, channel) => {
                c.selected = i;
                self.prefs.notifications.toggle(Some(status), channel);
                self.prefs.save();
                self.refresh_status();
            }
            Choice::Sounds(status) => self.open_status(status, true),
            Choice::Tone(status, tone) => {
                self.prefs.notifications.policies[status as usize].tone = tone;
                self.prefs.save();
                crate::notifications::play(tone);
                self.open_status(status, false);
                if let ActiveOverlay::Choices(c) = &mut self.overlay {
                    c.selected = 5;
                }
            }
            Choice::Directory(_, input) if complete => {
                self.palette_query.focus(&c.query, true);
                self.palette_query.commit(&mut c.query, None, &input, false);
                c.complete();
                self.menu_scroll.scroll_to_item(0);
            }
            Choice::Directory(path, _) => {
                let path = path.to_string_lossy().into_owned();
                let host = c.host.clone();
                let Some(target) = self.active_session().filter(|s| match &host {
                    Some(host) => host.matches(s),
                    None => s.remote_host_id.is_none(),
                }) else {
                    return;
                };
                if target.client.is_some() {
                    let id = target.id;
                    self.palette_query.blur();
                    self.palette_return = None;
                    self.overlay = ActiveOverlay::None;
                    self.queue_server_tab(id, Some(path), true, cx);
                    return;
                }
                let Some(session) = self
                    .active_session_mut()
                    .filter(|s| s.remote_host_id.is_none())
                else {
                    return;
                };
                if let Err(err) = session.new_tab_at(Some(path)) {
                    if let ActiveOverlay::Choices(c) = &mut self.overlay {
                        c.error = Some(err.to_string());
                    }
                } else {
                    self.palette_query.blur();
                    self.palette_return = None;
                    self.overlay = ActiveOverlay::None;
                }
            }
        }
    }

    pub(super) fn choices_key(
        &mut self,
        ks: &gpui::Keystroke,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        self.update_choices(cx);
        let ActiveOverlay::Choices(c) = &mut self.overlay else {
            return;
        };
        let marked = self.palette_query.marked(&c.query).is_some();
        match ks.key.as_str() {
            "enter" | "up" | "down" | "tab" if marked => return,
            "escape" if marked || !c.query.is_empty() => {
                c.query.clear();
                self.palette_query.start_edit("");
                c.edit();
                self.menu_scroll.scroll_to_item(0);
            }
            "escape" | "backspace" if c.query.is_empty() => {
                if let Page::Sound(status) = c.page {
                    self.open_status(status, false);
                    if let ActiveOverlay::Choices(c) = &mut self.overlay {
                        c.selected = c.rows.len().saturating_sub(1);
                        self.menu_scroll.scroll_to_item(c.selected);
                    }
                } else {
                    self.return_to_palette();
                }
            }
            "up" | "down" => {
                let index = c.step(if ks.key == "up" { -1 } else { 1 });
                self.menu_scroll.scroll_to_item(index);
                self.palette_mouse = Some(window.mouse_position());
            }
            "tab" if !matches!(c.page, Page::Directory(_)) => {}
            "tab" | "enter" => {
                let index = c.selected;
                self.apply_choice(index, ks.key == "tab", cx);
            }
            _ => {
                if let Some(ch) = ks.key_char.as_deref().filter(|_| {
                    !ks.modifiers.control && !ks.modifiers.alt && !ks.modifiers.platform
                }) {
                    self.palette_query.commit(&mut c.query, None, ch, false);
                    c.edit();
                    self.menu_scroll.scroll_to_item(0);
                }
            }
        }
        cx.stop_propagation();
        cx.notify();
    }

    pub(super) fn click_choice(&mut self, index: usize, revision: Uuid, cx: &mut Context<Self>) {
        if matches!(&self.overlay,ActiveOverlay::Choices(c) if c.revision==revision && index<c.rows.len())
        {
            self.apply_choice(index, false, cx);
        }
    }

    pub(super) fn choice_content(&self, c: &Choices) -> value_page::Content {
        let (title, placeholder) = match c.page {
            Page::Status(status) => (status.label(), status.hint()),
            Page::Sound(_) => ("Sound", "Select Sound…"),
            Page::Directory(_) => ("Go to Directory", "Path…"),
        };
        let rows = c
            .rows
            .iter()
            .map(|r| {
                let action = match r.action {
                    Choice::Directory(..) => value_page::Action::Folder(c.revision),
                    Choice::Sounds(_) => value_page::Action::Sounds(c.revision),
                    _ => value_page::Action::Choice(c.revision),
                };
                value_page::Row {
                    title: r.title.clone(),
                    detail: r.detail.clone(),
                    checked: r.checked,
                    action,
                }
            })
            .collect();
        value_page::Content {
            title,
            placeholder: self.tr(placeholder).into(),
            empty: c.error.clone().unwrap_or_default(),
            rows,
            selected: c.selected,
            text: c.query.clone(),
        }
    }
}

#[test]
fn editing_directory_drops_pending_navigation_and_old_clicks() {
    let mut c = Choices::new(Page::Directory(PathBuf::new()), String::new());
    let revision = c.revision;
    let listing = Arc::new(());
    let request = Arc::downgrade(&listing);
    c.listing = Some(listing);
    c.step(-1);
    c.defer(Navigation::Complete);
    c.edit();
    assert!(request.upgrade().is_none());
    assert_ne!(c.revision, revision);
    assert!(c.pending.is_empty());
    assert_eq!(c.selected, 0);
}

#[test]
fn rapid_tab_and_return_wait_for_each_directory_in_order() {
    use Navigation::*;
    let mut c = Choices::new(Page::Directory(PathBuf::new()), String::new());
    for key in [Move(1), Move(1), Complete, Move(-1), Complete, Move(1), Submit, Move(3), Submit] {
        c.defer(key);
    }
    let fill = |c: &mut Choices, count| {
        c.rows = (0..count).map(|_| Row {
            title: String::new(), detail: String::new(), checked: false,
            action: Choice::Directory(PathBuf::new(), String::new()),
        }).collect();
    };
    fill(&mut c, 6);
    assert_eq!(c.next_navigation(), (3, Some(Complete)));
    assert_eq!(c.selected, 2);
    c.complete();
    fill(&mut c, 4);
    assert_eq!(c.next_navigation(), (4, Some(Complete)));
    assert_eq!(c.selected, 3);
    c.complete();
    fill(&mut c, 3);
    assert_eq!(c.next_navigation(), (2, Some(Submit)));
    assert_eq!(c.selected, 1);
    assert!(c.pending.is_empty());
}

#[test]
fn a_new_working_directory_preserves_text_but_invalidates_pending_return() {
    let (pane, _wire) = TerminalPane::fixture_focus();
    let base = PathBuf::from(pane.cwd.lock().unwrap().clone());
    let mut c = Choices::new(Page::Directory(base), "src".into());
    c.origin = Some((Uuid::new_v4(), pane.clone()));
    let revision = c.revision;
    c.defer(Navigation::Submit);
    assert!(!c.refresh_base());
    *pane.cwd.lock().unwrap() = "other".into();
    assert!(c.refresh_base());
    assert_eq!(c.page, Page::Directory(PathBuf::from("other")));
    assert_eq!(c.query, "src");
    assert!(c.pending.is_empty());
    assert_ne!(c.revision, revision);
    c.defer(Navigation::Complete);
    c.defer(Navigation::Submit);
    assert_eq!(c.next_navigation(), (0, None));
    assert!(c.pending.is_empty());
}

#[test]
fn directory_filter_uses_current_then_matching_folders() {
    let base = std::env::temp_dir().join(format!("fugue-folders-{}", Uuid::new_v4()));
    for name in ["Beta", ".hidden", "alpha", "工作 区"] {
        std::fs::create_dir_all(base.join(name)).unwrap();
    }
    std::fs::write(base.join("alpha.txt"), b"").unwrap();
    let path = with_separator(&base);
    assert_eq!(
        folders(&base, &path),
        [
            base.clone(),
            base.join("alpha"),
            base.join("Beta"),
            base.join("工作 区")
        ]
    );
    assert_eq!(folders(&base, "AL"), [base.join("alpha")]);
    assert_eq!(folders(&base, "."), [base.join(".hidden")]);
    assert!(folders(&base, "\n").is_empty());
    std::fs::remove_dir_all(base).unwrap();
}
