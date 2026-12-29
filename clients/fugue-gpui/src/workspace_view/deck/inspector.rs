//! Right inspector in the Agents window. File reads are scoped to the
//! selected pane, including when a remote terminal has the same path.
pub(super) mod context;
mod diff;
mod folder;
pub(super) mod preview;
mod toast;
pub(super) use toast::Copied;
mod web;
use super::changes::Changes;
use super::composer::Draft;
use super::*;
use crate::terminal::workspace::Query;
use serde_json::Value;

#[derive(Default, Clone, Copy, PartialEq, Eq, Debug)]
enum Tab {
    #[default]
    Changes,
    Files,
    Preview,
}
#[derive(Default)]
struct Data {
    pane: Weak<TerminalPane>,
    pending_local: bool,
    cwd: String,
    pending: [Option<Uuid>; 2],
    error: [bool; 2],
    last_git: Option<Instant>,
    last_git_cost: Duration,
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    context_bounds: [std::rc::Rc<std::cell::Cell<Option<gpui::Bounds<Pixels>>>>; 2],
    git: Option<Changes>,
    listing: Option<Value>,
    requested_dir: String,
    collapsed: HashSet<String>,
    diff: diff::Layout,
    expanded: HashSet<String>,
}

type Owner = (Key, Option<crate::terminal::agent_prompt::Agent>);

/// Only the preview belongs to a conversation. Changes and Files are
/// shared choices, and the inspector's visibility belongs to the window.
#[derive(Default)]
pub(super) struct Preview {
    showing: bool,
    unseen: bool,
    web: web::Page,
    path: String,
    target_line: Option<usize>,
    from_link: bool,
    pending: Option<Uuid>,
    file: preview::File,
    source_scroll: gpui::UniformListScrollHandle,
    pub(super) document_scroll: ScrollHandle,
    pub(super) file_text: conversation::Timeline,
    pub(super) source_text: conversation::Timeline,
}
impl Preview {
    fn present(&self) -> bool {
        !self.path.is_empty() || self.web.has_page()
    }
    fn leave(&mut self, tab: Tab) {
        self.showing = tab == Tab::Preview && self.present();
        self.web.hide();
        self.file_text.release();
        self.source_text.release();
    }
}

#[derive(Default)]
struct Previews {
    owner: Option<Owner>,
    parked: HashMap<Owner, Preview>,
}
impl Previews {
    fn switch(&mut self, owner: Option<Owner>, active: &mut Preview, tab: Tab, choice: Tab) -> Tab {
        if self.owner == owner {
            return tab;
        }
        let mut old = std::mem::take(active);
        old.leave(tab);
        if let Some(previous) = self.owner.take() {
            if old.present() || old.web.has_model() {
                self.parked.insert(previous, old);
            }
        }
        if let Some(key) = &owner {
            if let Some(saved) = self.parked.remove(key) {
                *active = saved;
            }
        }
        self.owner = owner;
        if active.showing {
            Tab::Preview
        } else {
            choice
        }
    }
    // A response may arrive while its conversation is hidden. Match the
    // request itself so a closed or replaced preview cannot be resurrected.
    fn pending<'a>(&'a mut self, active: &'a mut Preview, id: Uuid) -> Option<&'a mut Preview> {
        if active.pending == Some(id) {
            Some(active)
        } else {
            self.parked.values_mut().find(|p| p.pending == Some(id))
        }
    }
}

// The palette also shows non-current threads. Keep only their last known
// totals, never full diffs or a strong reference to an inactive terminal.
struct ThreadStat {
    pane: Weak<TerminalPane>,
    cwd: String,
    totals: (usize, usize),
}

impl ThreadStat {
    fn matches(&self, pane: &Weak<TerminalPane>, cwd: &str) -> bool {
        self.pane.ptr_eq(pane) && self.cwd == cwd
    }
}

pub(super) struct Inspector {
    stats: HashMap<Key, ThreadStat>,
    toast: Option<toast::Toast>,
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    test_copy: Option<gpui::ClipboardItem>,
    #[cfg(windows)]
    control: web::Control,
    previews: Previews,
    pub(super) preview: Preview,
    choice: Tab,
    data: Data,
    tab: Tab,
    pub visible: bool,
    filter: Draft,
    address: Draft,
    pub(super) diff_text: conversation::Timeline,
    pub editing: bool,
    blink: settings_line::CaretTimer,
    wrap: bool,
    pub left: f32,
    pub bottom: f32,
    pub(super) right: f32,
    transition: Option<(Instant, f32)>,
    files_scroll: gpui::UniformListScrollHandle,
    change_scroll: ScrollHandle,
}

fn layout_file() -> std::path::PathBuf {
    FuguePreferences::config_path().with_file_name("agents-layout.json")
}
impl Default for Inspector {
    fn default() -> Self {
        let layout = std::fs::read(layout_file())
            .ok()
            .and_then(|bytes| serde_json::from_slice::<Vec<f32>>(&bytes).ok())
            .unwrap_or_default();
        let left = layout.first().copied().unwrap_or(264.);
        let right = layout.get(1).copied().unwrap_or(436.);
        let bottom = layout.get(2).copied().unwrap_or(236.);
        Self {
            stats: HashMap::new(),
            toast: None,
            #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
            test_copy: None,
            #[cfg(windows)]
            control: Default::default(),
            previews: Default::default(),
            preview: Default::default(),
            choice: Tab::Changes,
            data: Default::default(),
            tab: Tab::Changes,
            visible: true,
            filter: Draft::filter(),
            address: Draft::filter(),
            diff_text: Default::default(),
            editing: false,
            blink: Default::default(),
            wrap: false,
            left: left.clamp(220., 360.),
            bottom: bottom.clamp(140., 480.),
            right: right.clamp(310., 640.),
            transition: None,
            files_scroll: Default::default(),
            change_scroll: Default::default(),
        }
    }
}
fn available(width: f32, left: f32, preferred: f32) -> f32 {
    // Give the conversation its macOS minimum whenever the window permits.
    preferred.min((width - left - splitters::GRIP - 460.).max(310.))
}
impl Inspector {
    pub(super) fn input(&self) -> &Draft {
        if self.web_active() {
            &self.address
        } else {
            &self.filter
        }
    }
    pub(super) fn input_mut(&mut self) -> &mut Draft {
        if self.web_active() {
            &mut self.address
        } else {
            &mut self.filter
        }
    }
    pub(super) fn restore_editor(&mut self, address: bool) {
        let visible = if address { self.web_active() } else { self.visible && self.tab != Tab::Preview };
        if visible {
            self.input().line.restart_blink();
            self.editing = true;
        }
    }
    pub fn blur(&mut self) {
        self.address.line.blur();
        self.editing = false;
        self.filter.line.blur();
        self.blink.stop();
    }
    pub(super) fn dispose_previews(&mut self, cx: &mut App) {
        self.preview.dispose(cx);
        for (_, mut state) in self.previews.parked.drain() {
            state.dispose(cx);
        }
    }
    pub fn deactivate(&mut self) {
        // A native focus change during a WebView2 navigation must not
        // replace an in-progress address with the last committed URL.
        if self.editing && self.web_active() {
            self.address.line.blur();
            self.blink.stop();
        } else {
            self.blur();
        }
    }
    pub fn release(&mut self) {
        self.filter.line.release();
        self.address.line.release();
    }
    pub fn persist_layout(&self) {
        let path = layout_file();
        if let Some(dir) = path.parent() {
            let _ = std::fs::create_dir_all(dir);
        }
        if let Ok(value) = serde_json::to_vec(&[self.left, self.right, self.bottom]) {
            let _ = std::fs::write(path, value);
        }
    }
    pub fn moved(&mut self, e: &MouseMoveEvent) -> bool {
        if !self.editing {
            return false;
        }
        let d = self.input_mut();
        d.line.drag(&d.text, e)
    }
    fn progress(&self, motion: Motion) -> f32 {
        let end = if self.visible { 1. } else { 0. };
        let Some((time, from)) = self.transition else {
            return end;
        };
        if motion == Motion::Off || crate::config::reduce_motion() {
            return end;
        }
        from + (end - from) * Motion::ease_in_out(time.elapsed().as_secs_f32() / 0.16)
    }
    pub fn width(&mut self, left: f32, motion: Motion, w: &mut Window) -> (f32, f32) {
        let progress = self.progress(motion);
        if progress == if self.visible { 1. } else { 0. } {
            self.transition = None;
        } else {
            w.request_animation_frame();
        }
        (
            available(f32::from(w.viewport_size().width), left, self.right),
            progress,
        )
    }
    fn query(&self) -> Query {
        match self.tab {
            Tab::Changes => Query::Changes,
            Tab::Files => Query::Files(self.data.requested_dir.clone()),
            Tab::Preview => Query::Preview(self.preview.path.clone()),
        }
    }
    pub(super) fn changed_paths(&self) -> Vec<String> {
        self.data
            .git
            .iter()
            .flat_map(|git| &git.files)
            .map(|f| f.path.clone())
            .collect()
    }
    pub(super) fn workspace_root(&self) -> &str {
        &self.data.cwd
    }
    pub(super) fn listed_paths(&self) -> Vec<String> {
        let Some(entries) = self
            .data
            .listing
            .as_ref()
            .and_then(|v| v["entries"].as_array())
        else {
            return Vec::new();
        };
        entries
            .iter()
            .filter_map(|v| {
                Some(format!(
                    "{}{}",
                    v["rel_path"].as_str()?,
                    if v["is_dir"] == true { "/" } else { "" }
                ))
            })
            .collect()
    }
    fn matches(&self, name: &str) -> bool {
        let f = self.filter.text.trim();
        f.is_empty() || name.to_lowercase().contains(&f.to_lowercase())
    }
}
impl Agents {
    pub(super) fn sync_inspector(
        &mut self,
        pane: Option<&Arc<TerminalPane>>,
        cx: &mut Context<Self>,
    ) {
        // Only a pending tab created for this computer can read a folder
        // without a terminal. Never use a missing remote pane as a local one.
        let local_folder = self
            .selection
            .filter(|key| key.host.is_none() && self.pending.contains(*key))
            .and_then(|_| self.current())
            .map(|r| r.directory.clone())
            .filter(|s| !s.is_empty());
        let pending_local = local_folder.is_some();
        let i = &mut self.inspector;
        let owner = self
            .selection
            .map(|key| (key, pane.and_then(|p| p.agent())));
        if i.previews.owner != owner {
            self.link_menu = None;
            i.tab = i
                .previews
                .switch(owner.clone(), &mut i.preview, i.tab, i.choice);
            if std::mem::take(&mut i.preview.unseen) && !i.visible {
                i.transition = Some((Instant::now(), i.progress(self.motion)));
                i.visible = true;
            }
            i.blur();
            i.address = Draft::filter();
            i.filter = Draft::filter();
            cx.notify();
        }
        i.previews.parked.retain(|(key, _), state| {
            let keep = self.rows.iter().any(|r| r.key == *key);
            if !keep {
                state.dispose(cx);
            }
            keep
        });
        let cwd = pane
            .and_then(|p| p.cwd.lock().ok().map(|s| s.clone()))
            .or(local_folder)
            .unwrap_or_default();
        let weak = pane.map(Arc::downgrade).unwrap_or_default();
        if i.data.cwd != cwd || i.data.pending_local != pending_local || !weak.ptr_eq(&i.data.pane)
        {
            i.diff_text = Default::default();
            i.data = Data {
                pane: weak,
                pending_local,
                cwd,
                ..Default::default()
            };
            i.blur();
            i.filter = Draft::filter();
            i.change_scroll = Default::default();
            i.files_scroll = Default::default();
            cx.notify();
        }
        // The composer also displays the active repository. Keep that
        // snapshot fresh without asking for directory listings while hidden.
        if pane.is_none() && (!pending_local || !i.visible) {
            return;
        }
        if !i.visible && (owner.as_ref().is_none_or(|(_, a)| a.is_none()) || i.data.cwd.is_empty())
        {
            return;
        }
        let list = i.visible
            && i.tab == Tab::Files
            && i.data.pending[1].is_none()
            && i.data.listing.is_none()
            && !i.data.error[1];
        if i.data.pending[0].is_none()
            && i.data
                .last_git
                .is_none_or(|at| at.elapsed() >= context::git_interval(i.data.last_git_cost))
        {
            self.inspect(Query::Changes, cx);
        }
        if list {
            self.inspect(self.inspector.query(), cx);
        }
    }

    pub(super) fn preview_link(&mut self, path: &str, line: Option<usize>, cx: &mut Context<Self>) {
        if !self.inspector.visible {
            self.toggle_inspector(cx);
        }
        self.inspect_target(Query::Preview(path.to_owned()), true, line, cx);
    }
    fn inspect(&mut self, query: Query, cx: &mut Context<Self>) {
        self.inspect_target(query, false, None, cx);
    }
    fn inspect_target(
        &mut self,
        query: Query,
        from_link: bool,
        line: Option<usize>,
        cx: &mut Context<Self>,
    ) {
        let lookup = from_link.then(|| preview::Lookup::capture(self));
        let owner = self.selection;
        let i = &mut self.inspector;
        let pane = i.data.pane.upgrade();
        if pane.is_none() && !i.data.pending_local {
            return;
        }
        let slot = match &query {
            Query::Changes => 0,
            Query::Files(path) => {
                i.data.requested_dir.clone_from(path);
                1
            }
            Query::Preview(path) => {
                i.preview.clear_item(cx);
                i.preview.from_link = from_link;
                i.preview.target_line = line;
                i.tab = Tab::Preview;
                i.blur();
                i.preview.path = path.replace('\\', "/");
                2
            }
        };
        let id = Uuid::new_v4();
        if slot == 2 {
            i.preview.pending = Some(id);
        } else {
            i.data.pending[slot] = Some(id);
            i.data.error[slot] = false;
        }
        let cwd = i.data.cwd.clone();
        let started = Instant::now();
        cx.notify();
        let worker = crate::remote::runtime().spawn_blocking(move || {
            if let Query::Preview(rel) = &query {
                let (file, doc) = preview::File::read(pane.as_deref(), &cwd, rel, lookup.as_ref());
                let mut source = markdown::Document::default();
                source.pieces = file
                    .lines()
                    .iter()
                    .map(|line| markdown::Piece::code(line.clone(), file.language()))
                    .collect();
                return Some((Value::Null, None, Some((file, doc, source))));
            }
            let data = match pane {
                Some(pane) => pane.inspect_workspace(query, &cwd),
                None => crate::terminal::workspace::inspect_local(&cwd, query),
            }
            .ok()?;
            let git = (slot == 0).then(|| Changes::parse(&data));
            Some((data, git, None))
        });
        cx.spawn(async move |view, cx| {
            let result = worker.await.ok().flatten();
            let _ = view.update(cx, |v, cx| {
                let i = &mut v.inspector;
                if slot == 2 {
                    let Some(target) = i.previews.pending(&mut i.preview, id) else {
                        return;
                    };
                    target.pending = None;
                    if let Some((_, _, Some((mut file, doc, source)))) = result {
                        if let Some(path) = file.resolved.take() {
                            target.path = path;
                        }
                        target.file = file;
                        target.source_text = conversation::Timeline::document(source);
                        target.file_text = doc
                            .map(conversation::Timeline::document)
                            .unwrap_or_default();
                        target.scroll_to_link();
                    }
                    cx.notify();
                    return;
                }
                if i.data.pending[slot] != Some(id) {
                    return;
                }
                i.data.pending[slot] = None;
                if slot == 0 {
                    i.data.last_git = Some(Instant::now());
                    i.data.last_git_cost = started.elapsed();
                }
                if let Some((data, git, _)) = result {
                    match slot {
                        0 => {
                            // The pending ticket was checked above. A response for
                            // an old directory cannot populate the current pane.
                            if let Some(key) = owner.filter(|_| !i.data.pending_local) {
                                let totals = git.as_ref().map(Changes::totals).unwrap_or_default();
                                if totals == (0, 0) {
                                    i.stats.remove(&key);
                                } else {
                                    i.stats.insert(key, ThreadStat {
                                        pane: i.data.pane.clone(),
                                        cwd: i.data.cwd.clone(),
                                        totals,
                                    });
                                }
                            }
                            if git != i.data.git {
                                let old = i.data.git.iter().flat_map(|g| &g.files).map(|f| &f.path);
                                let new = git.iter().flat_map(|g| &g.files).map(|f| &f.path);
                                if old.ne(new) {
                                    v.composer.paths_changed(false);
                                }
                                i.data.git = git;
                                i.reset_changes();
                            }
                        }
                        1 => {
                            i.accept_listing(data);
                            v.composer.paths_changed(true);
                        }
                        _ => unreachable!(),
                    }
                } else {
                    i.data.error[slot] = true;
                }
                cx.notify();
            });
        })
        .detach();
    }

    pub(super) fn toggle_inspector(&mut self, cx: &mut Context<Self>) {
        self.finish_resize();
        let i = &mut self.inspector;
        i.transition = Some((Instant::now(), i.progress(self.motion)));
        i.visible = !i.visible;
        i.blur();
        let pane = self.current().and_then(|r| r.pane.upgrade());
        self.sync_inspector(pane.as_ref(), cx);
        cx.notify();
    }
    fn close_preview(&mut self, cx: &mut Context<Self>) {
        self.inspector.preview.clear_item(cx);
        self.inspector.address = Draft::filter();
        self.choose_tab(self.inspector.choice, cx);
    }
    fn choose_tab(&mut self, tab: Tab, cx: &mut Context<Self>) {
        let i = &mut self.inspector;
        i.blur();
        if i.tab != tab {
            i.diff_text.clear();
        }
        if tab == Tab::Files
            && i.data.pending[1].is_none()
            && i.data
                .listing
                .as_ref()
                .is_some_and(|l| l["entries"].as_array().is_some_and(Vec::is_empty))
            && !i.data.error[1]
        {
            i.data.listing = None;
        }
        if tab != Tab::Preview {
            i.choice = tab;
            i.preview.web.hide();
        }
        i.tab = tab;
        let pane = self.current().and_then(|r| r.pane.upgrade());
        self.sync_inspector(pane.as_ref(), cx);
        cx.notify();
    }
    pub(super) fn inspector_key(
        &mut self,
        e: &KeyDownEvent,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> bool {
        if self.inspector.visible
            && self.inspector.tab == Tab::Changes
            && !self.inspector.editing
            && e.keystroke.modifiers.control
            && e.keystroke.key == "c"
            && self.inspector.diff_text.copy_selection(cx)
        {
            cx.stop_propagation();
            return true;
        }
        if self.inspector.visible
            && self.inspector.tab == Tab::Preview
            && !self.inspector.editing
            && e.keystroke.modifiers.control
            && e.keystroke.key == "c"
            && (self.inspector.preview.file_text.copy_selection(cx)
                || self.inspector.preview.source_text.copy_selection(cx))
        {
            cx.stop_propagation();
            return true;
        }
        if self.web_key(e, w, cx) {
            return true;
        }
        let k = &e.keystroke;
        if k.modifiers.control && (k.key == "d" || k.modifiers.alt && k.key == "i") {
            if !e.is_held {
                self.toggle_inspector(cx);
            }
        } else if self.inspector.editing {
            #[cfg(windows)]
            crate::terminal::ime::finish_if_ended(self, w, cx);
            let i = &mut self.inspector;
            if i.input().line.composition_id().is_some() {
                return true;
            }
            match k.key.as_str() {
                "escape" | "enter" => i.blur(),
                "l" if k.modifiers.control => {
                    i.blur();
                    return false;
                }
                "w" if k.modifiers.control => return false,
                _ => {
                    let d = i.input_mut();
                    if d.line.key(&mut d.text, k, false, cx).is_none() {
                        return true;
                    }
                }
            }
        } else if k.modifiers.control && k.key == "r" && self.inspector.visible {
            let i = &self.inspector;
            if i.tab == Tab::Preview && i.preview.from_link {
                self.preview_link(&i.preview.path.clone(), i.preview.target_line, cx);
            } else {
                self.inspect(i.query(), cx);
            }
            self.thread.loaded = None;
            self.sync(cx);
        } else {
            return false;
        }
        cx.notify();
        cx.stop_propagation();
        true
    }
}

#[derive(Clone, Copy)]
struct Colors {
    bg: Hsla,
    card: Hsla,
    border: Hsla,
    raised: Hsla,
    track: Hsla,
    header: Hsla,
    green: Hsla,
    red: Hsla,
    blue: Hsla,
    weak: Hsla,
}
fn colors(dark: bool) -> Colors {
    let pick = |a, b| Hsla::from(rgb(if dark { b } else { a }));
    Colors {
        bg: pick(0xf8f9fb, 0x0e0f11),
        card: pick(0xf7f7fa, 0x141518),
        border: if dark {
            hsla(0., 0., 1., 0.075)
        } else {
            hsla(0., 0., 0., 0.08)
        },
        raised: pick(0xffffff, 0x1c1d22),
        track: if dark {
            hsla(0., 0., 1., 0.06)
        } else {
            hsla(0., 0., 0., 0.045)
        },
        header: pick(0xf1f2f6, 0x14151b),
        green: pick(0x16a34a, 0x34d399),
        red: pick(0xdc2626, 0xf87171),
        blue: pick(0x2563eb, 0x60a5fa),
        weak: pick(0x8b92a0, 0x6b7280),
    }
}
impl Inspector {
    pub(super) fn cover_web(&self) {
        self.preview.web.hide();
    }
    pub(super) fn retain_stats(&mut self, rows: &[Row]) {
        self.stats.retain(|key, stat| {
            rows.iter().any(|row| row.key == *key && row.pane.ptr_eq(&stat.pane))
        });
    }
    pub(super) fn thread_totals(&self, row: &Row) -> Option<(usize, usize)> {
        let stat = self.stats.get(&row.key)?;
        let pane = row.pane.upgrade()?;
        let cwd = pane.cwd.lock().ok()?;
        stat.matches(&row.pane, &cwd).then_some(stat.totals)
    }
}

pub(super) fn palette_counts((added, removed): (usize, usize), dark: bool) -> impl IntoElement {
    let c = colors(dark);
    div()
        .flex()
        .flex_shrink_0()
        .items_center()
        .gap(px(3.))
        .font_family("Consolas")
        .text_size(px(10.5))
        .font_weight(FontWeight::MEDIUM)
        .when(added > 0, |v| v.child(div().text_color(c.green).child(format!("+{added}"))))
        .when(removed > 0, |v| v.child(div().text_color(c.red).child(format!("-{removed}"))))
}
fn counts(a: usize, d: usize, c: Colors) -> impl IntoElement {
    div()
        .flex()
        .items_center()
        .gap(px(4.))
        .font_family("Consolas")
        .text_size(px(10.5))
        .font_weight(FontWeight::SEMIBOLD)
        .when(a > 0, |v| {
            v.child(div().text_color(c.green).child(format!("+{a}")))
        })
        .when(d > 0, |v| {
            v.child(div().text_color(c.red).child(format!("−{d}")))
        })
}
fn tool(id: &'static str, p: Palette) -> gpui::Stateful<gpui::Div> {
    toolbar_button(id, p, true)
}
fn toolbar_button(id: &'static str, p: Palette, enabled: bool) -> gpui::Stateful<gpui::Div> {
    div()
        .id(id)
        .flex()
        .flex_shrink_0()
        .items_center()
        .justify_center()
        .size(px(26.))
        .rounded(px(7.))
        .occlude()
        .text_color(p.muted)
        .when(enabled, |s| s.hover(move |s| s.bg(p.hover)))
        .when(!enabled, |s| s.opacity(0.4))
}
fn basename(name: &str) -> &str {
    name.trim_end_matches(['\\', '/'])
        .rsplit(['\\', '/'])
        .next()
        .unwrap_or(name)
}

impl Agents {
    pub(super) fn panel(
        &mut self,
        width: f32,
        progress: f32,
        p: Palette,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<gpui::AnyElement> {
        self.inspector.animate_changes(self.motion, w);
        self.inspector.sync_address();
        if progress <= 0. {
            self.inspector.preview.web.hide();
            return None;
        }
        let i = &mut self.inspector;
        let next = if i.editing && w.is_window_active() {
            i.input().line.caret_phase().1
        } else {
            None
        };
        i.blink.schedule(next, cx);
        let c = colors(self.theme.dark);
        let i = &self.inspector;
        let mut tabs = div()
            .flex()
            .items_center()
            .gap(px(2.))
            .p(px(2.))
            .bg(c.track)
            .rounded(px(8.))
            .flex_shrink_0();
        let total = i.data.git.as_ref().map_or((0, 0, 0), |s| {
            let (added, removed) = s.totals();
            (added, removed, s.files.len())
        });
        for (tab, name) in [
            (Tab::Changes, "Changes"),
            (Tab::Files, "Files"),
            (Tab::Preview, "Preview"),
        ] {
            if tab == Tab::Preview && !i.preview.present() {
                continue;
            }
            let active = i.tab == tab;
            tabs = tabs.child(
                div()
                    .id(("agents-inspector-tab", tab as usize))
                    .h(px(23.))
                    .occlude()
                    .px(px(if width < 375. { 5. } else { 10. }))
                    .rounded(px(6.))
                    .flex()
                    .gap(px(5.))
                    .items_center()
                    .text_size(px(12.))
                    .whitespace_nowrap()
                    .font_weight(if active {
                        FontWeight::SEMIBOLD
                    } else {
                        FontWeight::MEDIUM
                    })
                    .text_color(if active { p.ink } else { p.muted })
                    .when(active, |d| d.bg(c.raised).border_1().border_color(c.border))
                    .child(name)
                    .when(tab == Tab::Changes && width >= 395. && total.2 > 0, |d| {
                        if total.0 + total.1 > 0 {
                            d.child(counts(total.0, total.1, c))
                        } else {
                            d.child(
                                div()
                                    .text_color(c.weak)
                                    .text_size(px(11.))
                                    .child(total.2.to_string()),
                            )
                        }
                    })
                    .on_click(cx.listener(move |v, _, _, cx| v.choose_tab(tab, cx))),
            );
        }
        let zh = self.language.is_chinese();
        let theme = self.theme;
        let mut header = div()
            .h(px(44.))
            .w_full()
            .flex_shrink_0()
            .flex()
            .items_center()
            .pt(px(6.))
            .px(px(10.))
            .gap(px(6.))
            .border_b_1()
            .border_color(c.border)
            .child(tabs)
            .child(div().flex_1());
        if i.tab == Tab::Changes && total.2 > 0 {
            let collapsed = i
                .data
                .git
                .as_ref()
                .is_some_and(|g| g.files.iter().all(|f| i.data.collapsed.contains(&f.path)));
            let wrapping = i.wrap;
            header = header
                .child(
                    tool("agents-collapse", p)
                        .tooltip(move |_, cx| {
                            update_notice::detail(
                                match (collapsed, zh) {
                                    (true, true) => "展开全部 Diff",
                                    (false, true) => "折叠全部 Diff",
                                    (true, false) => "Expand all diffs",
                                    (false, false) => "Collapse all diffs",
                                },
                                theme,
                                cx,
                            )
                        })
                        .child(crate::chrome::chevron(
                            if collapsed { "down" } else { "up" },
                            10.,
                        ))
                        .on_click(cx.listener(move |v, _, _, cx| {
                            v.inspector.fold_changes(None, !collapsed);
                            cx.notify();
                        })),
                )
                .child(
                    tool("agents-wrap", p)
                        .tooltip(move |_, cx| {
                            update_notice::detail(
                                match (wrapping, zh) {
                                    (true, true) => "切换为水平滚动",
                                    (false, true) => "切换为自动换行",
                                    (true, false) => "Scroll horizontally",
                                    (false, false) => "Wrap lines",
                                },
                                theme,
                                cx,
                            )
                        })
                        .when(i.wrap, |s| s.bg(p.selected))
                        .child(symbol("▤", p.muted))
                        .on_click(cx.listener(|v, _, _, cx| {
                            v.inspector.wrap = !v.inspector.wrap;
                            cx.notify();
                        })),
                );
        }
        if i.tab != Tab::Preview {
            header = header.child(
                tool("agents-refresh", p)
                    .tooltip(move |_, cx| {
                        update_notice::detail(
                            if zh {
                                "刷新检查器"
                            } else {
                                "Refresh inspector"
                            },
                            theme,
                            cx,
                        )
                    })
                    .child(symbol("reconnect", p.muted))
                    .on_click(cx.listener(|v, _, _, cx| v.inspect(v.inspector.query(), cx))),
            );
        }
        let slot = i.tab as usize;
        let loaded = match i.tab {
            Tab::Changes => i.data.git.is_some(),
            Tab::Files => i.data.listing.is_some(),
            Tab::Preview => i.preview.pending.is_none(),
        };
        let failed = i.data.error.get(slot).copied().unwrap_or(false);
        let content = if i.tab == Tab::Files && failed {
            self.folder_message(true, p, c)
        } else if failed {
            self.empty(
                if zh {
                    "无法读取当前工作区"
                } else {
                    "Workspace unavailable"
                },
                if zh { "点此重试" } else { "Click to retry" },
                p,
            )
        } else if !loaded {
            self.empty(if zh { "正在读取…" } else { "Loading…" }, "", p)
        } else {
            match i.tab {
                Tab::Changes => self.changes(width, p, c, w, cx),
                Tab::Files => self.files(width, p, c, cx),
                Tab::Preview if i.preview.web.has_page() => self.web_content(width, p, c, w, cx),
                Tab::Preview => self.preview(width, p, c, w, cx),
            }
        };
        // The first CLI navigation can require approval before there is
        // any WebView. Keep the prompt reachable above the current tab.
        #[cfg(windows)]
        let notices = if self.inspector.tab == Tab::Preview && self.inspector.preview.web.has_page()
        {
            None
        } else {
            self.browser_notices(width, p, c, w, cx)
        };
        #[cfg(not(windows))]
        let notices: Option<gpui::AnyElement> = None;
        let mut body = div()
            .relative()
            .flex_1()
            .min_h_0()
            .w_full()
            .overflow_hidden()
            .child(content);
        if failed {
            body = body.child(
                div()
                    .absolute()
                    .inset_0()
                    .id("agents-retry")
                    .on_click(cx.listener(|v, _, _, cx| v.inspect(v.inspector.query(), cx))),
            );
        }
        Some(
            div()
                .absolute()
                .right_0()
                .top_0()
                .bottom_0()
                .w(px(width * progress))
                .opacity(progress)
                .bg(c.bg)
                .overflow_hidden()
                .child(
                    // Clip the panel as one piece. Its tab labels and file list should
                    // never switch to their narrow layout mid-transition.
                    div()
                        .h_full()
                        .w(px(width))
                        .flex()
                        .flex_col()
                        .child(header)
                        .children(notices)
                        .child(body),
                )
                .into_any_element(),
        )
    }
    fn empty(
        &self,
        title: impl Into<SharedString>,
        hint: &'static str,
        p: Palette,
    ) -> gpui::AnyElement {
        div()
            .size_full()
            .flex()
            .flex_col()
            .justify_center()
            .items_center()
            .gap(px(6.))
            .px(px(26.))
            .text_center()
            .child(div().font_weight(FontWeight::MEDIUM).child(title.into()))
            .child(div().text_size(px(12.)).text_color(p.muted).child(hint))
            .into_any_element()
    }
    fn filter_box(
        &self,
        count: Option<usize>,
        p: Palette,
        c: Colors,
        cx: &Context<Self>,
    ) -> impl IntoElement {
        let i = &self.inspector;
        let d = &i.filter;
        let mut theme = self.theme;
        theme.foreground = p.ink;
        theme.secondary = c.weak;
        theme.accent_solid = c.blue;
        let zh = self.language.is_chinese();
        let hint = match (zh, count.is_some()) {
            (true, true) => "过滤变更文件…",
            (true, false) => "过滤当前目录…",
            (false, true) => "Filter changed files…",
            _ => "Filter this folder…",
        };
        let focus = self.focus.clone();
        let target = cx.entity();
        div()
            .h(px(if count.is_some() { 43. } else { 41. }))
            .w_full()
            .flex_shrink_0()
            .flex()
            .items_center()
            .gap(px(8.))
            .px(px(10.))
            .border_b_1()
            .border_color(c.border)
            .child(
                div()
                    .id("agents-filter")
                    .h(px(27.))
                    .flex_1()
                    .min_w_0()
                    .flex()
                    .items_center()
                    .px(px(8.))
                    .gap(px(6.))
                    .bg(c.card)
                    .rounded(px(7.))
                    .border_1()
                    .border_color(if i.editing {
                        c.blue.opacity(0.6)
                    } else {
                        c.border
                    })
                    .cursor_text()
                    .child(crate::chrome::pane_symbol("⌕", c.weak))
                    .child(
                        div()
                            .relative()
                            .flex_1()
                            .min_w_0()
                            .h_full()
                            .overflow_hidden()
                            .child(
                                d.line
                                    .field(&d.text, hint, i.editing, false, false, 11.5, theme),
                            )
                            .when(i.editing, |s| {
                                s.child(
                                    gpui::canvas(
                                        |_, _, _| (),
                                        move |b, _, w, cx| {
                                            w.handle_input(
                                                &focus,
                                                ElementInputHandler::new(b, target),
                                                cx,
                                            );
                                        },
                                    )
                                    .absolute()
                                    .inset_0(),
                                )
                            }),
                    )
                    .when(!d.text.is_empty(), |s| {
                        s.child(
                            div()
                                .id("agents-clear-query")
                                .size(px(12.))
                                .rounded_full()
                                .flex_none()
                                .flex()
                                .items_center()
                                .justify_center()
                                .bg(c.weak)
                                .text_color(c.card)
                                .text_size(px(10.5))
                                .line_height(px(12.))
                                .child("×")
                                .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation())
                                .on_click(cx.listener(|v, _, _, cx| {
                                    v.inspector.filter = Draft::filter();
                                    cx.notify();
                                })),
                        )
                    })
                    .on_mouse_down(
                        MouseButton::Left,
                        cx.listener(|v, e: &MouseDownEvent, w, cx| {
                            v.composer.blur();
                            v.drawer.blur();
                            v.focus.focus(w);
                            v.inspector.diff_text.clear();
                            v.inspector.editing = true;
                            let d = &mut v.inspector.filter;
                            d.line.down(&d.text, e);
                            cx.notify();
                        }),
                    ),
            )
            .when_some(count, |s, n| {
                s.child(
                    div()
                        .text_size(px(11.))
                        .font_family("Consolas")
                        .text_color(c.weak)
                        .child(if zh {
                            format!("{n} 文件")
                        } else {
                            if n == 1 {
                                "1 file".into()
                            } else {
                                format!("{n} files")
                            }
                        }),
                )
            })
    }
}

fn code(text: &str, c: Colors, dark: bool) -> gpui::StyledText {
    static TOKENS: std::sync::LazyLock<regex::Regex> = std::sync::LazyLock::new(|| {
        regex::Regex::new(
        r#"(//.*|# .*)|("(?:[^"\\]|\\.)*"|'[^']*')|\b(fn|func|let|var|if|else|class|impl|return|import|const|mut|use|pub|struct|async|await|def|for|match|true|false|null|None|enum|self|private|public)\b|\b\d+(?:\.\d+)?\b"#).unwrap()
    });
    let spans = TOKENS
        .captures_iter(text)
        .map(|m| {
            let color = if m.get(1).is_some() {
                c.weak
            } else if m.get(2).is_some() {
                c.green
            } else if m.get(3).is_some() {
                rgb(if dark { 0xc4b5fd } else { 0x7e22ce }).into()
            } else {
                c.blue
            };
            (
                m.get(0).unwrap().range(),
                gpui::HighlightStyle {
                    color: Some(color),
                    ..Default::default()
                },
            )
        })
        .collect::<Vec<_>>();
    gpui::StyledText::new(text.to_string()).with_highlights(spans)
}

impl Agents {
    fn open_change(&mut self, path: &str, cx: &mut Context<Self>) {
        self.inspector.choice = Tab::Files;
        if let Some(dir) = path.strip_suffix('/') {
            self.inspector.blur();
            self.inspector.tab = Tab::Files;
            self.inspect(Query::Files(dir.to_string()), cx);
        } else {
            self.inspect(Query::Preview(path.to_string()), cx);
        }
    }
}

impl Agents {
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn inspector_state(
        &self,
    ) -> (bool, usize, usize, usize, String, usize, f32, f32) {
        let i = &self.inspector;
        (
            i.visible,
            i.data.git.as_ref().map_or(0, |g| g.files.len()),
            i.tab as usize,
            i.data.collapsed.len(),
            i.input().text.clone(),
            i.preview.file.lines().len(),
            i.left,
            i.right,
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn palette_totals_are_scoped_to_the_host_pane_and_working_directory() {
        let pane = Uuid::new_v4();
        let local = Key { host: None, pane };
        let remote = Key { host: Some(Uuid::new_v4()), pane };
        let handle = Weak::new();
        let stats = HashMap::from([(local, ThreadStat {
            pane: handle.clone(), cwd: "D:/one".into(), totals: (12, 3),
        })]);
        assert!(!stats.contains_key(&remote));
        assert!(stats[&local].matches(&handle, "D:/one"));
        assert!(!stats[&local].matches(&handle, "D:/two"));
    }

    fn owner(host: Option<Uuid>, pane: Uuid) -> Owner {
        (Key { host, pane }, None)
    }
    #[test]
    fn previews_restore_independently_but_follow_the_shared_files_or_changes_choice() {
        let mut saved = Previews::default();
        let mut active = Preview::default();
        let pane = Uuid::new_v4();
        let a = Some(owner(None, pane));
        let b = Some(owner(Some(Uuid::new_v4()), pane));
        let mut tab = saved.switch(a.clone(), &mut active, Tab::Files, Tab::Files);
        assert_eq!(tab, Tab::Files);
        active.path = "a.md".into();
        active.file.source = true;
        tab = saved.switch(b.clone(), &mut active, Tab::Preview, Tab::Files);
        assert_eq!(tab, Tab::Files);
        assert!(!active.present());
        active.path = "b.png".into();
        active.file.actual_size = true;
        tab = saved.switch(a.clone(), &mut active, Tab::Changes, Tab::Changes);
        assert_eq!(tab, Tab::Preview);
        assert!(active.file.source);
        assert_eq!(active.path, "a.md");
        tab = saved.switch(b, &mut active, Tab::Files, Tab::Files);
        assert_eq!(tab, Tab::Files);
        assert!(active.file.actual_size);
        assert_eq!(active.path, "b.png");
        tab = saved.switch(a, &mut active, Tab::Preview, Tab::Changes);
        assert_eq!(tab, Tab::Changes);
        assert_eq!(active.path, "a.md");
        assert!(active.file.source);
    }
    #[test]
    fn late_load_targets_only_its_own_still_open_preview() {
        let mut saved = Previews::default();
        let mut active = Preview::default();
        let a = Some(owner(None, Uuid::new_v4()));
        let b = Some(owner(None, Uuid::new_v4()));
        saved.switch(a.clone(), &mut active, Tab::Changes, Tab::Changes);
        let pending = Uuid::new_v4();
        active.path = "one.rs".into();
        active.pending = Some(pending);
        saved.switch(b.clone(), &mut active, Tab::Preview, Tab::Changes);
        let other = Uuid::new_v4();
        active.pending = Some(other);
        active.path = "two.rs".into();
        saved.pending(&mut active, pending).unwrap().target_line = Some(33);
        assert_eq!(active.target_line, None);
        saved.switch(a, &mut active, Tab::Preview, Tab::Files);
        assert_eq!(active.target_line, Some(33));
        active = Preview::default();
        assert!(saved.pending(&mut active, pending).is_none());
        assert_eq!(
            saved.switch(b, &mut active, Tab::Files, Tab::Files),
            Tab::Preview
        );
        assert_eq!(active.pending, Some(other));
    }
    #[test]
    fn limits_preserve_space_for_the_thread() {
        assert_eq!(basename("project/src/"), "src");
        assert_eq!(available(1380., 264., 436.), 436.);
        assert_eq!(available(960., 264., 640.), 310.);
        assert_eq!(available(1380., 264., 640.), 640.);
        assert_eq!(available(1280., 264., 640.), 549.);
        assert_eq!(available(960., 310., 620.), 310.);
        assert_eq!(available(1200., 0., 640.), 640.);
        assert_eq!(basename(r"C:\work\src\名字.rs"), "名字.rs");
    }
}
