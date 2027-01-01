//! The Agents window reads open panes without owning their terminals. The
//! window can outlive its original workspace and follow tabs across windows.
use super::*;
use super::shortcut_tip::DeckHelp;
mod activity;
mod approval;
mod background;
mod changes;
mod column;
mod commands;
mod composer;
mod conversation;
mod dialog;
mod drawer;
mod empty;
mod goal;
mod handoff_history;
mod header;
mod inspector;
mod links;
mod markdown;
mod paging;
use paging::scrollbar::Axis as RailAxis;
mod pending;
mod plan;
mod questions;
mod quotes;
mod splitters;
mod selection;
use splitters::{Edge, GRIP};
mod todos;
mod transition;
mod visibility;
use crate::terminal::transcript::{Message, Role, Target};
use gpui::{App, ScrollHandle, WindowHandle};
use std::{collections::HashSet, sync::Weak, time::Instant};

const MIN: (f32, f32) = (960., 620.);
const LIGHTS: (f32, f32) = (18., 18.);

pub(super) fn handle(cx: &App) -> Option<WindowHandle<Agents>> {
    cx.windows()
        .into_iter()
        .find_map(|w| w.downcast::<Agents>())
}

fn options(cx: &App) -> gpui::WindowOptions {
    let bounds = gpui::Bounds::centered(None, gpui::size(px(1380.), px(860.)), cx);
    gpui::WindowOptions {
        window_bounds: Some(gpui::WindowBounds::Windowed(bounds)),
        titlebar: Some(gpui::TitlebarOptions {
            title: Some("Fugue Agents".into()),
            appears_transparent: true,
            traffic_light_position: Some(gpui::point(px(LIGHTS.0), px(LIGHTS.1))),
        }),
        window_min_size: Some(gpui::size(px(MIN.0), px(MIN.1))),
        ..Default::default()
    }
}

/// Keep the server model current independently of terminal frame/blink timers.
pub(super) fn poll_sessions(cx: &mut Context<FugueWorkspace>) {
    cx.spawn(async move |model, cx| {
        loop {
            cx.background_executor().timer(Duration::from_millis(100)).await;
            if model.update(cx, |view, cx| {
                if view.poll_sessions(cx) {
                    cx.notify();
                }
            }).is_err() {
                break;
            }
        }
    }).detach();
}

/// Open the sole root window directly. Register its session model before
/// the first conversation scan, without creating a hidden terminal HWND.
pub(super) fn start(args: LaunchArgs, cx: &mut App) -> anyhow::Result<()> {
    cx.open_window(options(cx), move |w, cx| {
        let model = cx.new(|cx| FugueWorkspace::new_view(w, args, None, None, None, cx));
        SessionSource::install(model.clone(), cx);
        cx.new(|cx| Agents::new(&model, w, cx))
    })?;
    Ok(())
}

#[cfg(any(not(windows), feature = "visual-tests"))]
pub(super) fn show(w: &mut Window, cx: &mut Context<FugueWorkspace>) {
    let owner = cx.entity().downgrade();
    w.defer(cx, move |_, cx| {
        let Some(owner) = owner.upgrade() else { return };
        if let Some(window) = handle(cx) {
            if window
                .update(cx, |v, w, cx| {
                    v.owner = owner.downgrade();
                    v.sync(cx);
                    hotkey::show(w, cx);
                    v.focus.focus(w);
                })
                .is_ok()
            {
                return;
            }
        }
        let result = cx.open_window(options(cx),
            |w, cx| cx.new(|cx| Agents::new(&owner, w, cx)),
        );
        if let Err(err) = result {
            if crate::agents_app() {
                tracing::error!("Unable to open Fugue Agents: {err}");
                cx.quit();
                return;
            }
            owner.update(cx, |v, cx| {
                v.status_toast = Some((format!("Fugue Agents: {err}"), Instant::now()));
                cx.notify();
            });
        }
    });
}

#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug, serde::Serialize, serde::Deserialize)]
struct Key {
    host: Option<Uuid>,
    pane: Uuid,
}
#[derive(Clone)]
struct Row {
    key: Key,
    session: Uuid,
    tab: Uuid,
    window: SessionSource,
    pane: Weak<TerminalPane>,
    group: String,
    session_name: String,
    // Drafts search their own folder. Live tabs share the session's directory.
    session_dir: Option<String>,
    split: Option<(usize, usize)>,
    title: String,
    directory: String,
    icon: usize,
    phase: Option<Phase>,
    details: activity::Details,
}
impl Row {
    fn same(&self, r: &Self) -> bool {
        self.key == r.key
            && self.session == r.session
            && self.tab == r.tab
            && self.group == r.group
            && self.session_name == r.session_name
            && self.session_dir == r.session_dir
            && self.split == r.split
            && self.pane.ptr_eq(&r.pane)
            && self.window.window_id() == r.window.window_id()
            && self.title == r.title
            && self.icon == r.icon
            && self.phase == r.phase
            && self.details == r.details
            && self.directory == r.directory
    }
    fn reveal(&self, cx: &mut App) {
        #[cfg(windows)]
        if crate::agents_app() {
            let target = desktop::companion::Destination::Pane {
                host: self.key.host,
                pane: self.key.pane,
            };
            if let Err(err) = desktop::companion::open(false, target) {
                tracing::error!("Unable to reveal terminal: {err}");
            }
            return;
        }
        let _ = self.window.update(cx, |v, w, cx| {
            let Some(w) = w else { return };
            if v.destination_blocked() {
                hotkey::show(w, cx);
                return;
            }
            let Some(session) = v
                .sessions
                .iter_mut()
                .find(|s| s.id == self.session && s.remote_host_id == self.key.host)
            else {
                return;
            };
            if !session
                .panes
                .get(&self.key.pane)
                .is_some_and(|p| Weak::ptr_eq(&self.pane, &Arc::downgrade(p)))
                || !session.focus_in_tab(self.tab, self.key.pane)
            {
                return;
            }
            session.collapsed = false;
            v.active_session = self.session;
            v.focus_destination(w);
            hotkey::show(w, cx);
            cx.notify();
        });
    }
}

fn rows(cx: &App, preferred: Option<gpui::WindowId>, launches: &mut visibility::Launches) -> Vec<Row> {
    let now = Instant::now();
    let mut windows = SessionSource::all(cx);
    windows.sort_by_key(|h| (Some(h.window_id()) != preferred, h.window_id().as_u64()));
    let mut seen = HashSet::new();
    let mut rows = vec![];
    for window in windows {
        let Ok(view) = window.read(cx) else { continue };
        for s in &view.sessions {
            let group = match s.remote_host_name.as_deref() {
                Some(host) => format!("{} · {host}", s.name),
                None => s.name.clone(),
            };
            for tab in &s.tabs {
                let start = rows.len();
                let ids = launches.panes(s, tab, now);
                for (n, &id) in ids.iter().enumerate() {
                    let key = Key {
                        host: s.remote_host_id,
                        pane: id,
                    };
                    let Some(pane) = s.panes.get(&id) else {
                        continue;
                    };
                    if !seen.insert(key) {
                        continue;
                    }
                    let title = tab.label.as_deref().map(str::trim).filter(|s| !s.is_empty())
                        .map(str::to_owned).unwrap_or_else(|| pane.display_title());
                    let (phase, mut details) = activity::report(pane, tab.muted);
                    let directory = pane.short_cwd();
                    if tab.label.as_deref().is_none_or(|name| name.trim().is_empty()) {
                        details.path = activity::title_path(pane, &title, &directory, key.host.is_some());
                    }
                    rows.push(Row {
                        key,
                        session: s.id,
                        tab: tab.id,
                        window,
                        pane: Arc::downgrade(pane),
                        group: group.clone(),
                        session_name: s.name.clone(),
                        session_dir: Some(s.cwd.clone()),
                        split: (ids.len() > 1).then_some((n + 1, ids.len())),
                        title,
                        directory,
                        icon: crate::program::for_pane(pane),
                        phase,
                        details,
                    });
                }
                todos::share_split_list(rows[start..].iter_mut().map(|r| &mut r.details));
            }
        }
    }
    launches.finish_listing(now);
    rows
}

#[derive(Default)]
struct Conversation {
    snapshot: crate::terminal::transcript::composer::Snapshot,
    checklist: plan::Checklist,
    goal: goal::Card,
    approval: approval::Card,
    screen_question: Option<crate::terminal::transcript::questions::Request>,
    dialog: Option<dialog::Card>,
    dialog_rev: Option<u64>,
    dialog_text: conversation::Timeline,
    side_text: conversation::Timeline,
    side_rows: Vec<(usize, std::ops::Range<usize>)>,
    opening: empty::Opening,
    side_id: Option<Uuid>,
    side_panel: bool,
    target: Option<Target>,
    loaded: Option<Instant>,
    pending: Option<gpui::Task<()>>,
    messages: Vec<Message>,
    transcript_read: bool,
    carried: Vec<(usize, handoff_history::Switch)>,
    timeline: conversation::Timeline,
    scroll: ScrollHandle,
    reading: paging::Reading,
    progress: background::Progress,
    child: conversation::subagent::Sheet,
    bounds: Option<(f32, f32)>,
}

pub(super) struct Agents {
    owner: gpui::WeakEntity<FugueWorkspace>,
    focus: FocusHandle,
    lights: TrafficLights,
    icon: crate::app_icon::WindowIcon,
    choice: crate::app_icon::Choice,
    theme: crate::theme::ThemeColors,
    language: Language,
    pub(super) send_shortcut: SendShortcut,
    pub(super) tips: shortcut_tip::Tips,
    motion: Motion,
    rows: Vec<Row>,
    selection: Option<Key>,
    requested_thread: Option<(Key, Instant)>,
    memory: selection::Memory,
    side: activity::Sidebar,
    launches: visibility::Launches,
    search: Option<commands::Search>,
    pending: pending::Pending,
    header: header::Header,
    todos: todos::Cards,
    thread: Conversation,
    rail: Option<paging::scrollbar::Drag>,
    bookmarks: std::collections::VecDeque<paging::Bookmark>,
    column: column::Column,
    forms: std::collections::HashMap<Key, questions::Form>,
    link_menu: Option<links::Menu>,
    closing_link_menu: Option<links::Menu>,
    composer: composer::Composer,
    #[cfg(windows)]
    native_drop: paste_ui::drop_target::Site,
    inspector: inspector::Inspector,
    resize: Option<splitters::Drag>,
    gallery: conversation::photos::Gallery,
    screen: crate::terminal::transcript::Screen,
    drawer: drawer::Drawer,
    revision: Option<u64>,
    terminal: bool,
    sidebar: bool,
    slide: Option<transition::Clock>,
    palette_transition: commands::Transition,
}

impl Agents {
    #[cfg(windows)]
    pub(super) fn activate_target(
        &mut self, target: desktop::companion::Destination, w: &mut Window, cx: &mut Context<Self>,
    ) {
        if self.sheet_visible() { return; }
        self.focus.focus(w);
        self.requested_thread = match target {
            desktop::companion::Destination::Pane { host, pane } => {
                Some((Key { host, pane }, Instant::now()))
            }
            _ => None,
        };
        self.sync(cx);
    }

    fn sheet_visible(&self) -> bool {
        self.thread.child.open() || self.folder_sheet_visible()
    }

    fn request_window_close(&self, window: &mut Window, cx: &mut App) {
        // Recheck when the event is delivered. A directory check may have
        // presented its sheet since the last paint of the red button.
        if crate::agents_app() && self.owner.upgrade().is_some_and(|o| o.read(cx).close_prompt.is_some()) {
            return;
        }
        if !self.sheet_visible() {
            close_native(window, cx);
        }
    }

    fn new(owner: &gpui::Entity<FugueWorkspace>, w: &mut Window, cx: &mut Context<Self>) -> Self {
        let focus = cx.focus_handle();
        focus.focus(w);
        #[cfg(windows)]
        {
            let view = cx.weak_entity();
            w.on_window_should_close(cx, move |window, cx| {
                let _ = view.update(cx, |v, cx| v.request_window_close(window, cx));
                false
            });
            let _ = crate::terminal::ime::install(w);
        }
        w.set_window_title("Fugue Agents");
        #[cfg(windows)]
        if crate::agents_app() {
            desktop::companion::register(w, desktop::activation::Kind::Agents);
            cx.observe(owner, |_, _, cx| cx.notify()).detach();
        }
        cx.on_release(|v, cx| {
            #[cfg(windows)]
            v.tips.close_popup(cx);
            v.gallery.reset(cx);
            v.inspector.dispose_previews(cx)
        })
        .detach();
        cx.observe_window_activation(w, |v, w, cx| {
            v.composer.activate(w.is_window_active());
            v.activate_rename(w.is_window_active());
            v.activate_footer(w.is_window_active());
            if let Some(d) = v.question_editor_mut() {
                d.line.release();
                if w.is_window_active() {
                    d.line.restart_blink();
                }
            }
            if !w.is_window_active() {
                v.tips.interrupt(None);
                #[cfg(windows)]
                v.tips.close_popup(cx);
                v.cancel_editor_selection();
                v.cancel_session_drag(cx);
                v.cancel_sidebar_tab(cx);
                v.todos.dismiss_history();
                v.dismiss_permissions();
                v.link_menu = None;
                v.closing_link_menu = None;
                v.side.reset_menu();
                v.lights.reset();
                v.finish_resize();
                v.inspector.deactivate();
                v.inspector.preview.file_text.release();
                v.inspector.preview.source_text.release();
                v.thread.release_scrollbar();
                v.rail = None;
                v.thread.timeline.release();
                v.thread.approval.text.release();
                v.thread.dialog_text.release();
                v.thread.side_text.release();
                v.thread.opening.buffer.release();
                v.drawer.blur();
                v.thread.child.timeline.release();
            }
            cx.notify();
        })
        .detach();
        cx.spawn_in(w, async move |weak, cx| loop {
            cx.background_executor()
                .timer(Duration::from_millis(200))
                .await;
            if weak
                .update_in(cx, |v, w, cx| {
                    // Keep status and unread indicators live behind other windows.
                    // Defer expensive conversation reads until the window is active.
                    let foreground = w.is_window_active() || v.rows.is_empty();
                    v.sync_rows(foreground, cx);
                    if foreground {
                        v.sync_quota(cx);
                        v.sync_commands(cx);
                    }
                    if std::mem::take(&mut v.memory.reveal) {
                        // The first render measures the scroll viewport.
                        v.show_selection(cx);
                        cx.notify();
                    }
                    if v.tips.refresh_quota() {
                        cx.notify();
                    }
                    #[cfg(windows)]
                    v.poll_web(w, cx);
                })
                .is_err()
            {
                break;
            }
        })
        .detach();
        let workspace = owner.read(cx);
        let selection = workspace.active_session().and_then(|s| {
            Some(Key {
                host: s.remote_host_id,
                pane: s.focused_pane()?.id,
            })
        });
        let mut v = Self {
            owner: owner.downgrade(),
            focus,
            lights: Default::default(),
            icon: Default::default(),
            choice: workspace.prefs.app_icon,
            theme: workspace.theme(),
            language: workspace.prefs.language,
            send_shortcut: SendShortcut::load(),
            tips: shortcut_tip::Tips::default(),
            motion: workspace.prefs.motion,
            rows: vec![],
            selection,
            requested_thread: None,
            memory: selection::Memory::load(),
            side: activity::Sidebar::load(),
            launches: Default::default(),
            search: None,
            pending: Default::default(),
            header: Default::default(),
            todos: Default::default(),
            thread: Conversation::default(),
            rail: None,
            bookmarks: Default::default(),
            column: Default::default(),
            forms: Default::default(),
            link_menu: None,
            closing_link_menu: None,
            composer: Default::default(),
            #[cfg(windows)]
            native_drop: Default::default(),
            inspector: Default::default(),
            resize: None,
            gallery: Default::default(),
            screen: Default::default(),
            drawer: Default::default(),
            revision: None,
            terminal: false,
            sidebar: true,
            slide: None,
            palette_transition: Default::default(),
        };
        #[cfg(windows)]
        if let Err(error) = v.native_drop.install_agents(w, cx) {
            tracing::warn!("Agents drag and drop unavailable: {error}");
        }
        v.sync(cx);
        v
    }

    fn current(&self) -> Option<&Row> {
        self.rows.iter().find(|r| Some(r.key) == self.selection)
    }
    fn apply_selection(&mut self, key: Option<Key>, cx: &mut Context<Self>) {
        if self.selection != key {
            self.finish_resize();
            self.clear_rename();
            self.remember_reading();
            self.dismiss_permissions();
            self.leave_handoff();
            self.leave_questions();
            self.leave_models();
            self.todos.leave();
            self.pending.end_edit();
            self.pending.picker = None;
            self.pending.anchor.set(None);
            self.selection = key;
            self.thread = Conversation::default();
            self.revision = None;
            self.screen = Default::default();
            self.terminal = false;
            cx.notify();
        }
        self.read_current(cx);
    }

    fn sync_appearance(&mut self, cx: &mut Context<Self>) -> Option<gpui::WindowId> {
        self.owner.upgrade().map(|owner| {
            let v = owner.read(cx);
            let id = v.window_id;
            let appearance = (
                v.theme(),
                v.prefs.language,
                v.prefs.motion,
                v.prefs.app_icon,
            );
            if (self.theme, self.language, self.motion, self.choice) != appearance {
                self.revision = None;
                (self.theme, self.language, self.motion, self.choice) = appearance;
                cx.notify();
            }
            id
        })
    }
    fn sync(&mut self, cx: &mut Context<Self>) {
        self.sync_rows(true, cx);
    }

    fn sync_rows(&mut self, read_conversation: bool, cx: &mut Context<Self>) {
        let preferred = self.sync_appearance(cx);
        let mut next = rows(cx, preferred, &mut self.launches);
        activity::update_ages(&self.rows, &mut next);
        let follow = self.merge_pending(&mut next, cx);
        let follow = self.merge_handoffs(&next).or(follow);
        self.sync_sidebar_hosts(&next, cx);
        // The IPC request can arrive before the remote host or its agent
        // metadata. A manual selection cancels it without reactivating us.
        let requested = self.requested_thread.and_then(|(key, since)| {
            if since.elapsed() >= Duration::from_secs(12) {
                self.requested_thread = None;
                return None;
            }
            next.iter().any(|row| row.key == key).then_some(key)
        });
        let follow = requested.or(follow);
        let key = follow.or_else(|| self.next_selection(&next, cx));
        // Seed an empty Agents window with a draft. No PTY is created until send.
        if next.is_empty()
            && self.rows.is_empty()
            && !self.memory.waiting()
            && self.workspace_window(cx).is_some()
        {
            self.create_pending(true, None, cx);
            return;
        }
        if key != self.selection
            || follow.is_some()
            || next.len() != self.rows.len()
            || !next.iter().zip(&self.rows).all(|(a, b)| a.same(b))
        {
            let same = next.iter().find(|r| Some(r.key) == self.selection);
            let replaced = !same
                .zip(self.current())
                .is_some_and(|(a, b)| a.pane.ptr_eq(&b.pane));
            if replaced {
                self.leave_questions();
                self.revision = None;
                self.thread = Conversation::default();
            }
            self.retain_live_models(&next);
            self.inspector.retain_stats(&next);
            self.todos.retain(&next);
            self.forms
                .retain(|key, _| next.iter().any(|r| r.key == *key));
            self.bookmarks.retain(|b| next.iter().any(|r| b.matches(r)));
            self.rows = next;
            self.reconcile_sidebar_menu();
            if follow.is_some() {
                self.select(key, cx);
                if requested.is_some() { self.show_selection(cx); }
            } else if read_conversation || replaced || self.selection != key {
                self.apply_selection(key, cx);
            }
            cx.notify();
        } else if read_conversation {
            self.read_current(cx);
        }
    }

    fn read_current(&mut self, cx: &mut Context<Self>) {
        let pane = self.current().and_then(|r| r.pane.upgrade());
        self.drawer.bind(pane.as_ref());
        self.sync_inspector(pane.as_ref(), cx);
        let changed = if let Some(key) = self.selection.filter(|_| self.pending_tab().is_some()) {
            self.composer.bind_pending(key)
        } else {
            self.composer.bind(self.selection, pane.as_deref())
        };
        if changed {
            cx.notify();
        }
        let Some(pane) = pane else {
            if self.switching_permission() {
                self.dismiss_permissions();
                cx.notify();
            }
            self.sync_launch();
            return;
        };
        let rev = pane.dirty_rev.load(Ordering::Relaxed);
        if self.revision != Some(rev) {
            self.revision = Some(rev);
            let screen = pane.agents_frame(self.theme.dark);
            if screen != self.screen {
                if self.terminal || self.drawer.shown {
                    self.drawer.refresh(&self.screen.text, &screen.text);
                }
                self.screen = screen;
                cx.notify();
            }
        }
        let target = pane.transcript_target();
        if target != self.thread.target {
            self.leave_questions();
            self.thread = Conversation {
                target: target.clone(),
                ..Default::default()
            };
            if target.is_some() {
                self.recall_reading();
                if self.thread.messages.is_empty() {
                    self.begin_opening(cx);
                }
            }
            self.refresh_prompts(None);
            cx.notify();
        }
        self.sync_launch();
        self.bind_handoff(&pane);
        self.sync_side(&pane, changed, cx);
        if changed || self.thread.dialog_rev != Some(rev) {
            self.thread.dialog_rev = Some(rev);
            self.sync_goal();
            self.sync_dialog(&pane, cx);
        }
        self.read_model(&pane, cx);
        self.advance_permission(&pane, cx);
        self.refresh_progress(&pane, cx);
        self.read_subagent(cx);
        let Some(target) = target else { return };
        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
        if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("agents-reading")
            && self.selection.is_some_and(|key| key.host.is_none())
        {
            return; // Local deliveries are scripted. Remote paging uses the real server.
        }
        if self.thread.pending.is_some()
            || self
                .thread
                .loaded
                .is_some_and(|t| t.elapsed() < Duration::from_secs(2))
        {
            return;
        }
        let source = target.clone();
        let key = self.selection;
        let worker = crate::remote::runtime().spawn_blocking(move || source.deck_snapshot());
        self.thread.pending = Some(cx.spawn(async move |weak, cx| {
            let result = worker.await.unwrap_or_default();
            let _ = weak.update(cx, |v, cx| {
                if key != v.selection || v.thread.target.as_ref() != Some(&target) {
                    return;
                }
                v.thread.pending = None;
                v.thread.opening.started = None;
                v.thread.loaded = Some(Instant::now());
                let now = v
                    .current()
                    .and_then(|r| r.pane.upgrade())
                    .and_then(|p| p.transcript_target());
                if now.as_ref() != Some(&target) {
                    v.read_current(cx);
                    return;
                }
                let Some((messages, snapshot)) = result else {
                    cx.notify();
                    return;
                };
                if snapshot != v.thread.snapshot {
                    v.set_thread_snapshot(snapshot, cx);
                }
                if let Some(messages) = messages {
                    v.thread.transcript_read = true;
                    v.refresh_prompts(Some(messages));
                    if let Some(pane) = v.current().and_then(|r| r.pane.upgrade()) {
                        v.refresh_progress(&pane, cx);
                    }
                }
                cx.notify();
            });
        }));
    }

    fn fraction(&self) -> f32 {
        let end = if self.sidebar { 1. } else { 0. };
        let Some(clock) = self.slide else { return end };
        if crate::config::reduce_motion() { return end; }
        transition::sidebar(self.sidebar, self.motion, clock.elapsed())
    }
    fn toggle(&mut self, cx: &mut Context<Self>) {
        if self.side_renaming() {
            self.clear_rename();
        }
        self.dismiss_footer();
        self.side.reset_menu();
        self.finish_resize();
        self.slide = self.sidebar.then(transition::Clock::start);
        self.sidebar = !self.sidebar;
        cx.notify();
    }
    fn on_key(&mut self, e: &KeyDownEvent, w: &mut Window, cx: &mut Context<Self>) {
        if crate::agents_app() {
            if let Some(owner) = self.owner.upgrade().filter(|o| o.read(cx).close_prompt.is_some()) {
                owner.update(cx, |v, cx| v.close_prompt_key(e, w, cx));
                cx.stop_propagation();
                return;
            }
        }
        #[cfg(windows)]
        self.cancel_replaced_preedit(w, cx);
        // Match DeckPromptEditor: while the IME owns the keystroke, even
        // shortcuts that would move focus must wait for a commit or cancel.
        #[cfg(windows)]
        if self.composing() {
            crate::terminal::ime::finish_if_ended(self, w, cx);
            if self.composing() {
                self.lights.interrupt_for_input(w);
                let k = &e.keystroke;
                if k.modifiers.control
                    || matches!(k.key.as_str(), "enter" | "up" | "down" | "escape")
                {
                    cx.stop_propagation();
                }
                return;
            }
        }
        // Match the stacking order. A parked sidebar filter or tab rename
        // must not consume Escape or Enter intended for the topmost sheet.
        if self.photo_key(e, cx)
            || self.menu_key(e, w, cx)
            || self.subagent_key(e, cx)
            || (self.folder_sheet_visible() && self.directory_key(e, w, cx))
            || self.permission_key(e, cx)
            || self.attachment_key(e, w, cx)
            || (e.keystroke.key == "escape" && self.cancel_session_drag(cx))
            || self.sidebar_menu_key(e, w, cx)
            || self.footer_key(e, w, cx)
            || (e.keystroke.key == "escape" && self.cancel_sidebar_tab(cx))
            || self.header_key(e, w, cx)
            || self.directory_key(e, w, cx)
            || self.todo_key(e, cx)
            || self.model_key(e, w, cx)
            || self.command_key(e, w, cx)
        {
            // A higher overlay consumed the key before it reached the lights.
            self.lights.interrupt_for_input(w);
            return;
        }
        if self.lights.key(e, w, cx) {
            return;
        }
        if e.keystroke.modifiers.control && matches!(e.keystroke.key.as_str(), "." | "period") {
            if !e.is_held {
                self.toggle_activity(cx);
            }
            cx.stop_propagation();
            return;
        }
        if self.follow_key(e, w, cx)
            || self.question_key(e, w, cx)
            || (self.pending_tab().is_none() && self.drawer_key(e, w, cx))
            || self.inspector_key(e, w, cx)
            || self.prompt_key(e, w, cx)
        {
            return;
        }
        let k = &e.keystroke;
        if k.modifiers.control {
            if e.is_held {
                return;
            }
            match k.key.as_str() {
                "a" if !k.modifiers.shift
                    && !k.modifiers.alt
                    && !self.terminal
                    && (self.thread.opening.buffer.select_message()
                        || self.thread.timeline.select_message()) =>
                {
                    cx.notify()
                }
                "c" if self.thread.opening.buffer.copy_selection(cx)
                    || self.thread.side_text.copy_selection(cx)
                    || self.thread.dialog_text.copy_selection(cx)
                    || self.thread.approval.text.copy_selection(cx)
                    || self.thread.timeline.copy_selection(cx) =>
                {
                    ()
                }
                "b" => self.toggle(cx),
                "w" => self.request_window_close(w, cx),
                "r" => {
                    self.thread.loaded = None;
                    self.sync(cx);
                }
                _ => return,
            }
        } else {
            match k.key.as_str() {
                "up" | "down" => self.navigate(k.key == "up", cx),
                "enter" => {
                    if let Some(row) = self.current() {
                        row.reveal(cx);
                    }
                }
                "escape" if self.terminal => {
                    self.set_terminal(false, self.drawer.shown, cx);
                }
                "left" | "right" => self.fold_selected(k.key == "right", cx),
                _ => return,
            }
        }
        cx.stop_propagation();
    }
    fn content(&mut self, p: Palette, w: &mut Window, cx: &mut Context<Self>) -> gpui::AnyElement {
        if self.pending_tab().is_some() && self.thread.messages.is_empty() {
            return div().size_full().into_any_element();
        }
        if self.selection.is_none() {
            return div()
                .size_full()
                .flex()
                .items_center()
                .justify_center()
                .text_color(p.muted)
                .child(if self.language.is_chinese() {
                    "没有打开的会话"
                } else {
                    "No open sessions"
                })
                .into_any_element();
        }
        self.sync_buffer();
        if self.thread.messages.is_empty() {
            return self.empty_content(p, cx);
        }
        let mut body = self.column.body();
        let first = self.thread.carried.last().map_or(0, |c| c.0);
        let earlier = self.has_earlier() && first < self.thread.messages.len();
        let reuse = self.thread.reusable_heights(
            self.column.text_width(), w.scale_factor(), self.language.is_chinese(),
        );
        let placement = self.thread.placement();
        let mut items = Vec::with_capacity(self.thread.messages.len());
        let mut button = None;
        let mut child = 0;
        for row in 0..self.thread.messages.len() {
            if row == first && earlier {
                button = Some(child);
                body = body.child(self.earlier_button(p, cx));
                child += 1;
            }
            items.push(child);
            child += 1;
            let element = match reuse.get(row).copied().flatten() {
                Some(height) => div().w_full().h(px(height)).flex_shrink_0().into_any_element(),
                None => self.message_row(row, p, w, cx),
            };
            body = body.child(placement.mark(row, element));
            if let Some((_, switch)) = self.thread.carried.iter().find(|(end, _)| *end == row + 1) {
                body = body.child(handoff_history::divider(&switch.label, p));
                child += 1;
            }
        }
        let body = self.track_rows(
            body.children(self.launch_status(p))
                .children(self.carried_sync(p))
                .children(self.work_status(p, cx)),
            items,
            button,
            reuse,
        );
        let list = div()
            .id("agents-conversation")
            .size_full()
            .flex()
            .flex_col()
            .items_start()
            .text_size(px(15.))
            .line_height(px(23.))
            .track_scroll(&self.thread.scroll)
            .on_scroll_wheel(cx.listener(|v, _, _, _| v.thread.reader_input()))
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(|v, e: &MouseDownEvent, _, cx| v.conversation_margin(e, cx)),
            )
            .map(column::vertical)
            .child(placement.wrap(body, &self.thread.scroll));
        div()
            .relative()
            .size_full()
            .child(list)
            .child(self.conversation_scrollbar(p, w, cx))
            .children(self.jump_button(p, w, cx))
            .into_any_element()
    }
}

#[derive(Clone, Copy)]
struct Palette {
    canvas: Hsla,
    sidebar: Hsla,
    ink: Hsla,
    muted: Hsla,
    hover: Hsla,
    selected: Hsla,
    bubble: Hsla,
}
impl Palette {
    // Plain Agents fields use DeckPalette even when the terminal theme
    // supplies its own foreground and selection colors.
    fn editor_theme(self, mut theme: crate::theme::ThemeColors) -> crate::theme::ThemeColors {
        theme.foreground = self.ink;
        theme.secondary = self.tertiary();
        theme.accent_solid = self.accent();
        theme
    }

    fn pill(self) -> Hsla {
        if self.canvas.l < 0.5 {
            hsla(0., 0., 1., 0.06)
        } else {
            hsla(0., 0., 0., 0.05)
        }
    }

    fn amber(self) -> Hsla {
        rgb(if self.canvas.l < 0.5 { 0xfbbf24 } else { 0xd97706 }).into()
    }

    fn accent_soft(self) -> Hsla {
        self.accent().opacity(if self.canvas.l < 0.5 { 0.14 } else { 0.11 })
    }

    fn strong_border(self) -> Hsla {
        if self.canvas.l < 0.5 {
            hsla(0., 0., 1., 0.145)
        } else {
            hsla(0., 0., 0., 0.16)
        }
    }

    fn card_border(self) -> Hsla {
        if self.canvas.l < 0.5 {
            hsla(0., 0., 1., 0.075)
        } else {
            hsla(0., 0., 0., 0.08)
        }
    }
}

// DeckAgentIcon uses an unframed mark at inline sizes and a tile on the rail.
fn inline_icon(id: usize, dark: bool) -> impl IntoElement {
    inline_icon_at(id, dark, 15.)
}

fn inline_icon_at(id: usize, dark: bool, size: f32) -> impl IntoElement {
    let colors = match crate::program::catalog_id(id) {
        "claude" => (0xc95b34, 0xe6835c),
        "codex" => (0x18181b, 0xf3f4f6),
        "trae" => (0x0f9d58, 0x32f08c),
        "antigravity" => (0x8c896b, 0x8c896b),
        "cursor" => (0x474740, 0x474740),
        "grok" => (0x111111, 0xf5f5f5),
        _ => (0x525866, 0x9ca3af),
    };
    let ink = rgb(if dark { colors.1 } else { colors.0 }).into();
    div()
        .size(px(size))
        .flex_shrink_0()
        .flex()
        .items_center()
        .justify_center()
        .child(crate::program::header(id, ink).size(px(size * 0.84)))
}

fn popover_tip(at: f32, above: bool, fill: Hsla, border: Hsla) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |b, _, w, _| {
            let point = |x, y| b.origin + gpui::point(px(x), px(if above { y } else { 10. - y }));
            for outline in [false, true] {
                let mut shape = if outline {
                    gpui::PathBuilder::stroke(px(1.))
                } else {
                    gpui::PathBuilder::fill()
                };
                shape.move_to(point(0., 0.));
                shape.curve_to(point(6., 3.), point(3., 0.));
                shape.line_to(point(11., 8.));
                shape.curve_to(point(17., 8.), point(14., 11.));
                shape.line_to(point(22., 3.));
                shape.curve_to(point(28., 0.), point(25., 0.));
                if !outline {
                    shape.close();
                }
                if let Ok(path) = shape.build() {
                    w.paint_path(path, if outline { border } else { fill });
                }
            }
        },
    )
    .absolute()
    .w(px(28.))
    .h(px(10.))
    .left(px(at - 15.))
    .when(above, |s| s.bottom(px(-10.)))
    .when(!above, |s| s.top(px(-10.)))
}

fn palette(dark: bool) -> Palette {
    let color = |light, night| Hsla::from(rgb(if dark { night } else { light }));
    Palette {
        canvas: color(0xfcfcfd, 0x0a0a0c),
        sidebar: color(0xf5f6f8, 0x101113),
        ink: color(0x111318, 0xf3f4f6),
        muted: color(0x525866, 0x9ca3af),
        bubble: color(0xefeff2, 0x1b1c20),
        hover: if dark {
            hsla(0., 0., 1., 0.055)
        } else {
            hsla(0., 0., 0., 0.045)
        },
        selected: if dark {
            hsla(0., 0., 1., 0.09)
        } else {
            hsla(0., 0., 0., 0.075)
        },
    }
}

impl Render for Agents {
    fn render(&mut self, w: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        #[cfg(windows)]
        self.native_drop.clear();
        self.icon.sync(self.choice, w, cx);
        let p = palette(self.theme.dark);
        self.side.tick(self.motion, w);
        self.tick_link_menu(w);
        self.prepare_rename(w, cx);
        if w.is_window_active() {
            self.mark_conversation_shown(cx);
        }
        self.directory_blink(w, cx);
        self.question_blink(w, cx);
        self.follow_blink(w, cx);
        self.advance_commands(w);
        let fraction = self.fraction();
        if fraction == if self.sidebar { 1. } else { 0. } {
            self.slide = None;
        } else {
            w.request_animation_frame();
        }
        // The viewport takes the final width immediately. Row wrapping settles
        // separately while the sidebar clips and fades.
        self.thread.timeline.begin_frame();
        self.gallery.bind(self.selection, &self.thread.target, cx);
        self.gallery.tick(self.motion, w, cx);
        let total = f32::from(w.viewport_size().width);
        let thread = self.selection.is_some() && self.pending_tab().is_none();
        let reserve = if thread && self.inspector.visible {
            310. + GRIP
        } else {
            0.
        };
        let sidebar = self.inspector.left.min((total - reserve - 340.).max(220.));
        let width = if self.sidebar { sidebar } else { 0. };
        let (panel_width, progress) = if thread {
            self.inspector.width(width, self.motion, w)
        } else {
            (0., 0.)
        };
        let right = (panel_width + GRIP) * progress;
        let (prompt_height, prompt) = self.compose(width, right, p, w, cx);
        let inspector = self.panel(panel_width, progress, p, w, cx);
        let (drawer_height, terminal_panel) =
            self.draw_terminal(width, right, prompt_height, p, w, cx);
        self.update_column(total - width - right, cx);
        self.thread.bounds = Some((
            total - width - right,
            f32::from(w.viewport_size().height) - prompt_height - drawer_height - column::HEADER,
        ));
        self.thread.observe_reading();
        let mut side = div()
            .absolute()
            .left_0()
            .top_0()
            .w(px(sidebar * fraction))
            .h_full()
            .opacity(fraction)
            .overflow_hidden();
        if fraction > 0. {
            side = side.child(
                div()
                    .relative()
                    .w(px(sidebar))
                    .h_full()
                    .bg(p.sidebar)
                    .child(self.list(p, sidebar, w, cx))
                    .child(self.sidebar_footer(p, sidebar, w, cx)),
            );
        }

        self.side.schedule_attention(w, cx);
        let (title, tools) = self.draw_header(total, width, right, p, w, cx);
        let folders = self.folder_overlay(p, w, cx);
        // Busy-session confirmations belong on the visible Agents window.
        let close = if crate::agents_app() {
            self.owner.upgrade().and_then(|owner| {
                owner.update(cx, |v, cx| v.render_close_prompt(w, cx))
            })
        } else { None };
        let controls = if self.sheet_visible() || close.is_some() {
            crate::chrome::WindowControls::StandardSheetParent
        } else {
            crate::chrome::WindowControls::Standard
        };
        let models = self.model_overlay(p, w, cx);
        let permissions = self.permission_overlay(w, cx);
        let overlay = self.command_overlay(p, w, cx);
        div()
            .size_full()
            .relative()
            .overflow_hidden()
            .bg(p.canvas)
            .text_color(p.ink)
            .text_size(px(13.))
            .line_height(px(18.))
            .track_focus(&self.focus)
            .child(self.context_menu_release(cx))
            .child(self.rail_capture(cx))
            .capture_key_down(cx.listener(|v, _: &KeyDownEvent, _, cx| {
                if v.tips.interrupt(None) { cx.notify(); }
            }))
            .on_key_down(cx.listener(Self::on_key))
            .on_mouse_move(cx.listener(|v, e: &MouseMoveEvent, _, cx| {
                if e.pressed_button == Some(MouseButton::Left) {
                    if v.update_session_drag(e.position, cx) || v.update_sidebar_tab(e.position, cx) { return; }
                } else {
                    v.cancel_session_drag(cx);
                    v.cancel_sidebar_tab(cx);
                }
                if v.resize.is_some() {
                    if e.pressed_button == Some(MouseButton::Left) {
                        v.resize_to(e.position, false, cx);
                    } else {
                        v.finish_resize();
                        cx.notify();
                    }
                    return;
                }
                if let Some(d) = v.side.filter_editor_mut() {
                    if d.line.drag(&d.text, e) {
                        cx.notify();
                    }
                    return;
                }
                if let Some(d) = &mut v.header.edit {
                    if d.line.drag(&d.text, e) {
                        cx.notify();
                    }
                    return;
                }
                if let Some(m) = &mut v.pending.picker {
                    if m.field.line.drag(&m.field.text, e) {
                        cx.notify();
                    }
                    return;
                }
                if let Some(s) = &mut v.search {
                    if s.field.line.drag(&s.field.text, e) {
                        cx.notify();
                    }
                    return;
                }
                if let Some(d) = &mut v.pending.edit {
                    if d.line.drag(&d.text, e) {
                        cx.notify();
                    }
                    return;
                }
                if let Some(d) = v.follow_editor_mut() {
                    if d.line.drag(&d.text, e) { cx.notify(); }
                    return;
                }
                if let Some(d) = v.question_editor_mut() {
                    if d.line.drag(&d.text, e) {
                        cx.notify();
                    }
                    return;
                }
                if v.composer.drag(e, cx) || v.drawer.moved(e) || v.inspector.moved(e) {
                    cx.notify();
                }
            }))
            .on_mouse_up(
                MouseButton::Left,
                cx.listener(|v, e: &gpui::MouseUpEvent, _, cx| {
                    if v.finish_session_drag(e.position, cx) || v.finish_sidebar_tab(e.position, cx) {
                        cx.stop_propagation();
                        return;
                    }
                    v.resize_to(e.position, true, cx);
                    if let Some(d) = v.side.filter_editor_mut() {
                        d.line.release();
                    }
                    if let Some(d) = &mut v.header.edit {
                        d.line.release();
                    }
                    if let Some(s) = &mut v.search {
                        s.field.line.release();
                    }
                    if let Some(m) = &mut v.pending.picker {
                        m.field.line.release();
                    }
                    if let Some(d) = &mut v.pending.edit {
                        d.line.release();
                    }
                    if let Some(d) = v.question_editor_mut() {
                        d.line.release();
                    }
                    if let Some(d) = v.follow_editor_mut() { d.line.release(); }
                    v.composer.release(cx);
                    v.inspector.release();
                    v.inspector.preview.file_text.release();
                    v.inspector.preview.source_text.release();
                    v.inspector.diff_text.release();
                    v.drawer.release();
                    v.thread.child.timeline.release();
                    v.thread.timeline.release();
                    v.thread.approval.text.release();
                    v.thread.dialog_text.release();
                    v.thread.side_text.release();
                    v.thread.opening.buffer.release();
                }),
            )
            .on_modifiers_changed(cx.listener(|v, e: &gpui::ModifiersChangedEvent, w, cx| {
                v.lights.tiles.modifiers(e.modifiers.alt, w, cx);
                if v.lights.hovered() {
                    cx.notify();
                }
            }))
            .child(
                div()
                    .absolute()
                    .left(px(width))
                    .right(px(right))
                    .top(px(column::HEADER))
                    .bottom(px(prompt_height + drawer_height))
                    .overflow_hidden()
                    .on_mouse_down(
                        MouseButton::Left,
                        cx.listener(|v, _, _, cx| {
                            v.thread.timeline.clear();
                            v.thread.approval.text.clear();
                            v.thread.dialog_text.clear();
                            v.thread.side_text.clear();
                            v.thread.opening.buffer.clear();
                            v.inspector.preview.file_text.clear();
                            v.inspector.preview.source_text.clear();
                            v.inspector.diff_text.clear();
                            v.inspector.blur();
                            v.drawer.blur();
                            v.composer.blur();
                            cx.notify();
                        }),
                    )
                    .when(!self.terminal, |el| el.child(self.content(p, w, cx))),
            )
            .child(
                div()
                    .absolute()
                    .left(px(width))
                    .right(px(right))
                    .top(px(column::HEADER - 1.))
                    .h(px(1.))
                    .bg(if self.theme.dark {
                        hsla(0., 0., 1., 0.075)
                    } else {
                        hsla(0., 0., 0., 0.08)
                    }),
            )
            .children(terminal_panel)
            .children(prompt)
            .child(transition::layer(side, self.sidebar))
            .child(
                div()
                    .absolute()
                    .top_0()
                    .left_0()
                    .w_full()
                    .h(px(column::HEADER))
                    .when(!self.gallery.showing(), crate::chrome::draggable),
            )
            .child(title)
            .child(tools)
            .children(inspector)
            .when(progress == 1., |s| {
                s.child(
                    self.splitter(Edge::Inspector, panel_width, p, cx)
                        .left(px(total - right)),
                )
            })
            .when(self.sidebar, |s| {
                s.child(
                    self.splitter(Edge::Sidebar, width, p, cx)
                        .left(px(width - GRIP)),
                )
            })
            .child(
                div()
                    .id("agents-sidebar")
                .deck_help(match (self.sidebar, self.language.is_chinese()) {
                    (true, true) => "隐藏侧边栏 (Ctrl+B)",
                    (false, true) => "显示侧边栏 (Ctrl+B)",
                    (true, false) => "Hide Sidebar (Ctrl+B)",
                    (false, false) => "Show Sidebar (Ctrl+B)",
                })
                    .occlude()
                    .absolute()
                    .top(px(12.))
                    .left(px(91.75))
                    .w(px(30.))
                    .h(px(26.))
                    .rounded(px(6.))
                    .flex()
                    .items_center()
                    .justify_center()
                    .hover(move |s| s.bg(p.hover))
                    .child(symbol("◧", p.muted))
                    .on_click(cx.listener(|v, _, _, cx| v.toggle(cx))),
            )
            .when(self.sidebar, |s| {
                s.child(self.activity_button(p, width, cx))
                    .child(self.top_button(false, width, p, cx))
                    .child(self.top_button(true, width, p, cx))
            })
            .children(self.todo_history(p, w, cx))
            .children(self.preview_toast(p, w))
            .when(!self.thread.child.open(), |s| {
                s.children(self.link_popup(right, w, cx))
            })
            .children(self.lights.mount(
                w,
                LIGHTS,
                controls,
                self.motion,
                &self.theme,
                cx.listener(|v, _, w, cx| v.request_window_close(w, cx)),
            ))
            .children(self.lights.tiles.popup(
                w,
                LIGHTS,
                MIN,
                self.language,
                self.motion,
                self.theme,
            ))
            .children(models)
            .children(permissions)
            .children(overlay)
            .children(folders)
            .children(self.subagent_sheet(p, w, cx))
            .when(self.thread.child.open(), |s| {
                s.children(self.link_popup(right, w, cx))
            })
            .child(self.selection_capture(cx))
            .children(self.sidebar_drag_overlay(p, sidebar, cx))
            .children(self.session_drag_capture(cx))
            .children(self.sidebar_menu(right, w, cx))
            .children(self.footer_popup(p, sidebar, w, cx))
            .children(self.photo_viewer(p, w, cx))
            .children(close)
            .child(self.tips.layer(w, self.theme, shortcut_tip::Scope::Agents, cx))
    }
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl Agents {
    pub(super) fn sample_card(
        &mut self,
        name: &str,
        phase: Option<f32>,
        cx: &mut Context<Self>,
    ) -> bool {
        let enabled = self.motion != Motion::Off && !crate::config::reduce_motion();
        let run = match name {
            "todos" => &mut self.todos.animation,
            "goal" => &mut self.thread.goal.motion,
            "hosted" => &mut self.thread.checklist.transition,
            _ => unreachable!(),
        };
        assert_eq!(run.is_some(), enabled, "missing or unexpected {name} animation");
        if let Some(run) = run {
            run.pin(phase);
            cx.notify();
        }
        enabled
    }
    pub(super) fn layout_menu_open(&self) -> bool {
        self.lights.tiles.showing()
    }
    pub(super) fn selection_menu_open(&self) -> bool {
        self.link_menu.is_some()
    }
    pub(super) fn toolbar_width(&self) -> f32 {
        self.inspector.left
    }
    pub(super) fn selection_scroll(&self) -> f32 {
        self.thread.scroll.offset().y.into()
    }
    pub(super) fn sample_appearance(&self) -> (bool, bool) {
        (self.theme.dark, self.language.is_chinese())
    }
    pub(super) fn snapshot(
        &self,
    ) -> (Option<Uuid>, Vec<(bool, String)>, bool, bool, usize, String) {
        (
            self.selection.map(|key| key.pane),
            self.thread
                .messages
                .iter()
                .map(|m| (m.is_user(), m.text.clone()))
                .collect(),
            self.sidebar,
            self.terminal,
            self.rows.len(),
            self.screen.text.clone(),
        )
    }
}
