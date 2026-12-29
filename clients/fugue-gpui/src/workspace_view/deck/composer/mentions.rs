//! Workspace references. Keep path indexing off the paint thread. Never
//! resolve a remote terminal's working directory on the Windows machine.
use super::*;
use std::{collections::BTreeSet, path::Path};
mod add;
const LIMIT: usize = 150_000;
fn query(text: &str) -> Option<&str> {
    let (prefix, word) = text.rsplit_once('@')?;
    if prefix
        .chars()
        .next_back()
        .is_some_and(|c| !c.is_whitespace())
        || word.contains(char::is_whitespace)
    {
        return None;
    }
    Some(word)
}

pub(in crate::workspace_view::deck) fn index(root: &str) -> Vec<String> {
    use std::process::Command;
    let base = Path::new(root);
    if !base.is_absolute() || !base.is_dir() {
        return Vec::new();
    }
    let mut git = Command::new("git");
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        git.creation_flags(0x08000000);
    }
    let mut paths = BTreeSet::new();
    let list = git
        .current_dir(base)
        .args([
            "ls-files",
            "--cached",
            "--others",
            "--exclude-standard",
            "-z",
        ])
        .output()
        .ok()
        .filter(|o| o.status.success());
    if let Some(data) = list {
        for bytes in data.stdout.split(|b| *b == 0).take(LIMIT) {
            if let Ok(path) = std::str::from_utf8(bytes) {
                if !path.is_empty() && !path.chars().any(char::is_control) {
                    paths.insert(path.to_owned());
                }
            }
        }
    } else {
        let mut stack = vec![base.to_path_buf()];
        while let Some(dir) = stack.pop() {
            let Ok(files) = std::fs::read_dir(dir) else {
                continue;
            };
            for entry in files.flatten() {
                if paths.len() >= LIMIT {
                    break;
                }
                let Ok(kind) = entry.file_type() else {
                    continue;
                };
                let path = entry.path();
                let name = entry.file_name();
                let name = name.to_string_lossy();
                if name.starts_with('.') || name.chars().any(char::is_control) {
                    continue;
                }
                if kind.is_dir() {
                    if !matches!(
                        name.as_ref(),
                        "node_modules"
                            | "target"
                            | "build"
                            | "dist"
                            | "DerivedData"
                            | "__pycache__"
                            | "vendor"
                            | "Pods"
                    ) {
                        stack.push(path)
                    }
                } else if kind.is_file() {
                    if let Ok(rel) = path.strip_prefix(base) {
                        paths.insert(rel.to_string_lossy().replace('\\', "/"));
                    }
                }
            }
            if paths.len() >= LIMIT {
                break;
            }
        }
    }
    let dirs: Vec<_> = paths
        .iter()
        .flat_map(|path| {
            path.match_indices('/')
                .map(move |(i, _)| path[..=i].to_string())
        })
        .collect();
    paths.extend(dirs);
    paths.into_iter().collect()
}

// DeckFuzzyMatch compares both the entire path and the filename alone.
pub(super) fn score(needle: &[char], path: &str) -> Option<i32> {
    let chars: Vec<_> = path.chars().collect();
    let lower: Vec<_> = path.to_lowercase().chars().collect();
    if lower.len() != chars.len() {
        return None;
    }
    let name = chars.iter().rposition(|c| *c == '/').map_or(0, |i| i + 1);
    let greedy = |start: usize| {
        let (mut next, mut total, mut prev, mut first) = (0usize, 0i32, None, None);
        for i in start..chars.len() {
            if lower[i] != needle[next] {
                continue;
            }
            first.get_or_insert(i);
            total += 10;
            if i == 0 || chars[i - 1] == '/' {
                total += 30
            } else if "_-. ".contains(chars[i - 1])
                || (chars[i - 1].is_lowercase() && chars[i].is_uppercase())
            {
                total += 20
            }
            if prev == Some(i) {
                total += 15
            }
            if i >= name {
                total += 10
            }
            prev = Some(i + 1);
            next += 1;
            if next == needle.len() {
                return Some(total - (first.unwrap().saturating_sub(name) / 16) as i32);
            }
        }
        None
    };
    Some(
        greedy(0).max(greedy(name))? - (chars.len() / 8) as i32
            + if lower[name..].starts_with(needle) {
                60
            } else {
                0
            },
    )
}

fn rank(word: &str, paths: &[String], changed: &[String], recent: &[String]) -> Vec<String> {
    let mut seen = HashSet::new();
    let candidates = changed
        .iter()
        .chain(recent)
        .chain(paths)
        .filter(|p| seen.insert(p.as_str()));
    if word.is_empty() {
        return candidates
            .filter(|p| {
                changed.contains(p)
                    || recent.contains(p)
                    || p.strip_suffix('/').is_some_and(|s| !s.contains('/'))
            })
            .take(50)
            .cloned()
            .collect();
    }
    let q: Vec<_> = word.to_lowercase().chars().collect();
    let mut ranked: Vec<_> = candidates
        .filter_map(|path| {
            let mut value = score(&q, path)?;
            if changed.contains(path) {
                value += 40
            }
            if let Some(i) = recent.iter().position(|p| p == path) {
                value += (35 - i as i32 * 3).max(10)
            }
            if path.ends_with('/') {
                value -= 5
            }
            Some((-value, path))
        })
        .collect();
    ranked.sort_unstable();
    ranked
        .into_iter()
        .take(50)
        .map(|(_, p)| p.clone())
        .collect()
}

fn folder_tail(path: &str, fits: impl Fn(usize) -> bool) -> String {
    use unicode_segmentation::UnicodeSegmentation;
    let start = path.grapheme_indices(true).rev()
        .take_while(|(i, _)| fits(*i))
        .last().map_or(path.len(), |(i, _)| i);
    format!("…{}", &path[start..])
}

// Keep the immediate parent visible when the filename, change badge and
// Tab key leave too little room for a long relative directory.
fn mention_folder(path: String, color: Hsla) -> gpui::Div {
    div()
        .min_w_0()
        .flex_1()
        .h(px(18.))
        .overflow_hidden()
        .font_family("Consolas")
        .child(gpui::canvas(
            |_, _, _| (),
            move |bounds, _, window, cx| {
                if path.is_empty() || bounds.size.width <= px(0.) {
                    return;
                }
                let shape = |text: &str| {
                    let run = gpui::TextRun {
                        len: text.len(),
                        font: window.text_style().font(),
                        color,
                        background_color: None,
                        underline: None,
                        strikethrough: None,
                    };
                    window.text_system().shape_line(text.to_owned().into(), px(11.), &[run], None)
                };
                let mut line = shape(&path);
                if line.width > bounds.size.width {
                    let room = bounds.size.width - shape("…").width;
                    if room < px(0.) {
                        return;
                    }
                    let tail = folder_tail(&path, |i| line.width - line.x_for_index(i) <= room);
                    line = shape(&tail);
                }
                let _ = line.paint(bounds.origin, bounds.size.height, window, cx);
            },
        ).size_full())
}

#[derive(Default)]
pub(super) struct Mentions {
    root: String,
    recent: Vec<String>,
    paths: Arc<Vec<String>>,
    loaded: Option<Instant>,
    indexing: Option<Uuid>,
    request: Option<Uuid>,
    query: Option<String>,
    dirty: bool,
    results: Vec<String>,
    selected: usize,
    list_id: Uuid,
    scroll: ScrollHandle,
}
impl Mentions {
    pub(super) fn list(&self) -> Option<scroll::List> {
        (!self.results.is_empty()).then(|| scroll::List {
            id: self.list_id,
            count: self.results.len(),
            selected: self.selected,
            handle: self.scroll.clone(),
        })
    }

    pub(super) fn remember(&mut self, path: &str) {
        self.recent.retain(|p| p != path);
        self.recent.insert(0, path.to_owned());
        self.recent.truncate(30);
    }
    pub(super) fn dismiss(&mut self) {
        self.request = None;
        self.query = None;
        self.dirty = false;
        self.results.clear();
        self.selected = 0;
        self.scroll = Default::default();
    }

    fn invalidate(&mut self) {
        // Retain the previous path until refresh can transfer the selection.
        // Neither a pending ranking nor an old click may consume stale rows.
        self.request = None;
        self.dirty = self.query.is_some();
    }

    fn install(&mut self, results: Vec<String>, previous: Option<String>) {
        self.request = None;
        self.selected = previous
            .and_then(|path| results.iter().position(|s| *s == path))
            .unwrap_or(0);
        self.results = results;
        self.list_id = Uuid::new_v4();
    }
}
#[derive(Default)]
pub(super) struct Attachments {
    pub(super) menu: bool,
    ticket: Uuid,
    changes: bool,
    selected: Option<Add>,
    scroll: ScrollHandle,
    pointer: Option<gpui::Point<gpui::Pixels>>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum Add {
    Commands,
    Mention,
    File,
    Changes,
    All,
    Path(String),
}
impl Attachments {
    fn enter_changes(&mut self, keyboard: bool) {
        if !self.changes {
            self.scroll = Default::default();
        }
        self.changes = true;
        self.selected = keyboard.then_some(Add::All);
        if keyboard {
            self.scroll.scroll_to_item(0);
        }
    }

    fn leave_changes(&mut self) {
        self.changes = false;
        self.selected = Some(Add::Changes);
        self.scroll = Default::default();
    }

    fn hover(&mut self, child: bool, action: &Add, enabled: bool) -> bool {
        if (child && !self.changes)
            || (enabled && self.selected.as_ref() == Some(action) && self.changes == child
                && *action != Add::Changes)
        {
            return false;
        }
        if !child && *action == Add::Changes && enabled {
            if self.changes && self.selected.is_none() {
                return false;
            }
            self.enter_changes(false);
        } else {
            if !child && self.changes {
                self.leave_changes();
            } else if !enabled && self.selected.is_none() {
                return false;
            }
            self.selected = enabled.then(|| action.clone());
        }
        true
    }

    fn step(&mut self, actions: &[(Add, String, bool)], key: &str) {
        // Track the action, not the row number. Git can refresh the list
        // between a key press and a later confirmation.
        let mut enabled = actions.iter().enumerate().filter(|(_, row)| row.2);
        let cur = actions.iter().position(|row| Some(&row.0) == self.selected.as_ref());
        let next = match key {
            "home" => enabled.next(),
            "end" => enabled.next_back(),
            "up" => enabled.clone().rev().find(|(i, _)| cur.is_none_or(|n| *i < n))
                .or_else(|| enabled.next_back()),
            _ => enabled.clone().find(|(i, _)| cur.is_none_or(|n| *i > n))
                .or_else(|| enabled.next()),
        };
        self.selected = next.map(|(i, row)| {
            if self.changes {
                self.scroll.scroll_to_item(i);
            }
            row.0.clone()
        });
    }
}
impl Agents {
    pub(super) fn refresh_mentions(&mut self, cx: &mut Context<Self>) {
        let Some(dest) = self.composer.active.as_ref() else {
            return;
        };
        let word = self.composer.editor_word().map(str::to_owned);
        let Some(word) = word else {
            if self.composer.mentions.query.is_some() {
                self.composer.mentions.dismiss()
            }
            return;
        };
        let local = dest.key.host.is_none();
        let root = if local {
            self.inspector.workspace_root().to_owned()
        } else {
            format!(
                "remote:{:?}:{}",
                dest.key.host,
                self.inspector.workspace_root()
            )
        };
        let m = &mut self.composer.mentions;
        if m.root != root {
            *m = Mentions {
                root: root.clone(),
                ..Default::default()
            };
        }
        if local
            && m.indexing.is_none()
            && m.loaded
                .is_none_or(|t| t.elapsed() > Duration::from_secs(20))
        {
            let id = Uuid::new_v4();
            m.indexing = Some(id);
            let task = crate::remote::runtime().spawn_blocking(move || index(&root));
            cx.spawn(async move |weak, cx| {
                let paths = task.await.unwrap_or_default();
                let _ = weak.update(cx, |v, cx| {
                    let m = &mut v.composer.mentions;
                    if m.indexing == Some(id) {
                        m.paths = Arc::new(paths);
                        m.indexing = None;
                        m.loaded = Some(Instant::now());
                        m.invalidate();
                        cx.notify();
                    }
                });
            })
            .detach();
        }
        let same = m.query.as_ref() == Some(&word);
        if same && !m.dirty {
            return;
        }
        let previous = m.results.get(m.selected).filter(|_| same).cloned();
        m.dismiss();
        m.query = Some(word.clone());
        let changed = self.inspector.changed_paths();
        let paths = if local {
            m.paths.clone()
        } else {
            Arc::new(self.inspector.listed_paths())
        };
        let recent = m.recent.clone();
        if paths.len() < 3000 {
            m.install(rank(&word, &paths, &changed, &recent), previous);
        } else {
            let id = Uuid::new_v4();
            m.request = Some(id);
            let job = crate::remote::runtime()
                .spawn_blocking(move || rank(&word, &paths, &changed, &recent));
            cx.spawn(async move |weak, cx| {
                let paths = job.await.unwrap_or_default();
                let _ = weak.update(cx, |v, cx| {
                    let m = &mut v.composer.mentions;
                    if m.request == Some(id) {
                        m.install(paths, previous);
                        cx.notify()
                    }
                });
            })
            .detach();
        }
    }
    fn take_mention(&mut self, path: &str, cx: &mut Context<Self>) {
        let Some(word) = self.composer.editor_word() else { return };
        let mentions = &self.composer.mentions;
        if mentions.dirty
            || mentions.query.as_deref() != Some(word)
            || !mentions.results.iter().any(|s| s == path)
        {
            return;
        }
        let Some(d) = self.composer.editor() else {
            return;
        };
        let Some(at) = d.text.rfind('@') else { return };
        let range = d.text[..at].encode_utf16().count()..d.text.encode_utf16().count();
        d.line.commit(&mut d.text, Some(range), "", false);
        d.edited();
        self.composer.mentions.dismiss();
        self.cite(path, None, cx);
    }
    pub(super) fn mention_key(&mut self, e: &KeyDownEvent, cx: &mut Context<Self>) -> bool {
        let k = &e.keystroke;
        if self.composer.editor_word().is_none() {
            return false;
        }
        self.refresh_mentions(cx);
        let m = &mut self.composer.mentions;
        let n = m.results.len();
        if n == 0 && m.request.is_none() && m.indexing.is_none() {
            return false;
        }
        match k.key.as_str() {
            "escape" => {
                let d = self.composer.editor().unwrap();
                let end = d.text.encode_utf16().count();
                d.line.commit(&mut d.text, Some(end..end), " ", false);
                d.edited();
                self.composer.mentions.dismiss();
            }
            "up" | "down" if n > 0 => {
                m.selected = (m.selected + if k.key == "up" { n - 1 } else { 1 }) % n;
            }
            "enter" | "tab" => {
                if !e.is_held {
                    if let Some(path) = m.results.get(m.selected).cloned() {
                        self.take_mention(&path, cx);
                    }
                }
            }
            _ => return false,
        }
        cx.notify();
        true
    }
    fn add_actions(&self, changed: &[String], child: bool) -> Vec<(Add, String, bool)> {
        let zh = self.language.is_chinese();
        let mut actions = vec![];
        if child {
            actions.push((
                Add::All,
                if zh {
                    format!("全部引用（{} 个）", changed.len())
                } else {
                    format!("Reference all ({})", changed.len())
                },
                !changed.is_empty(),
            ));
            actions.extend(
                changed
                    .iter()
                    .take(40)
                    .cloned()
                    .map(|s| (Add::Path(s.clone()), s, true)),
            );
        } else {
            actions.push((
                Add::Mention,
                if zh {
                    "引用文件或文件夹…"
                } else {
                    "Reference file or folder…"
                }
                .into(),
                true,
            ));
            actions.push((
                Add::File,
                if zh {
                    "添加图片或文件…"
                } else {
                    "Add images or files…"
                }
                .into(),
                self.can_attach(),
            ));
            if !changed.is_empty() {
                actions.push((
                    Add::Changes,
                    if zh {
                        "本次改动的文件"
                    } else {
                        "Changed files"
                    }
                    .into(),
                    true,
                ));
            }
            if self.offers_commands() {
                let enabled = self.can_open_commands();
                let label = match (zh, enabled) {
                    (true, true) => "命令…",
                    (true, false) => "命令…（先清空输入框）",
                    (false, true) => "Commands…",
                    (false, false) => "Commands… (clear draft first)",
                };
                actions.push((Add::Commands, label.into(), enabled));
            }
        }
        actions
    }

    pub(in crate::workspace_view::deck) fn attachment_key(
        &mut self,
        e: &KeyDownEvent,
        w: &Window,
        cx: &mut Context<Self>,
    ) -> bool {
        if !self.composer.attachments.menu {
            return false;
        }
        let key = e.keystroke.key.as_str();
        let changed = self.inspector.changed_paths();
        if self.composer.attachments.changes && changed.is_empty() {
            self.composer.attachments.leave_changes();
        }
        let actions = self.add_actions(&changed, self.composer.attachments.changes);
        let state = &mut self.composer.attachments;
        state.pointer = Some(w.mouse_position());
        match key {
            "up" | "down" | "home" | "end" => state.step(&actions, key),
            "left" | "escape" if state.changes => {
                state.leave_changes();
            }
            "escape" => *state = Default::default(),
            "enter" | "space" | "right" if !e.is_held => {
                if let Some((action, _, _)) = actions.into_iter().find(|(a, _, enabled)| {
                    *enabled && Some(a) == state.selected.as_ref()
                }) {
                    if key != "right" || action == Add::Changes {
                        self.add_action(action, w, cx);
                    }
                }
            }
            _ if e.keystroke.modifiers.control || e.keystroke.modifiers.alt => {
                *state = Default::default();
                cx.notify();
                return false;
            }
            _ => {}
        }
        cx.stop_propagation();
        cx.notify();
        true
    }

    fn add_action(&mut self, action: Add, w: &Window, cx: &mut Context<Self>) {
        if action != Add::Changes {
            self.composer.attachments = Default::default();
        }
        match action {
            Add::Changes => self.composer.attachments.enter_changes(true),
            Add::Commands => {
                if self.can_open_commands() && self.offers_commands() {
                    self.set_command("/", cx)
                }
            }
            Add::Mention => {
                self.composer.focused = true;
                self.inspector.blur();
                self.drawer.blur();
                if let Some(d) = self.composer.editor() {
                    let end = d.text.encode_utf16().count();
                    let what = if d.text.is_empty() || d.text.ends_with(char::is_whitespace) {
                        "@"
                    } else {
                        " @"
                    };
                    d.line.commit(&mut d.text, Some(end..end), what, false);
                    d.edited();
                }
            }
            Add::File => self.add_paths(w, cx),
            Add::All => {
                for path in self.inspector.changed_paths() {
                    self.cite(&path, None, cx)
                }
            }
            Add::Path(path) => self.cite(&path, None, cx),
        }
        cx.notify();
    }
    pub(super) fn add_button(&self, p: Palette, cx: &mut Context<Self>) -> impl IntoElement {
        let theme = self.theme;
        let menu = self.composer.attachments.menu;
        let tip = match (self.language.is_chinese(), self.offers_commands()) {
            (true, true) => "引用文件、改动或使用命令（也可直接输入 @ 或 /）",
            (true, false) => "引用文件或改动（也可直接输入 @）",
            (false, true) => "Reference files or changes, or use commands. You can also type @ or /.",
            (false, false) => "Reference files or changes. You can also type @.",
        };
        div()
            .id("agents-add-path")
            .size(px(28.))
            .rounded(px(8.))
            .flex()
            .flex_shrink_0()
            .items_center()
            .justify_center()
            .when(menu, |s| s.bg(p.selected))
            .when(!menu, |s| s.hover(move |s| s.bg(p.hover)))
            .tooltip(move |_, cx| crate::workspace_view::update_notice::detail(tip, theme, cx))
            .child(symbol("+", p.muted))
            .on_click(cx.listener(|v, _, w, cx| {
                v.composer.attachments = if v.composer.attachments.menu {
                    Attachments::default()
                } else {
                    v.cover_editor();
                    Attachments {
                        menu: true,
                        ticket: Uuid::new_v4(),
                        pointer: Some(w.mouse_position()),
                        ..Default::default()
                    }
                };
                cx.stop_propagation();
                cx.notify();
            }))
    }
    pub(super) fn attachment_popup(
        &self,
        width: f32,
        left: f32,
        p: Palette,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<gpui::AnyElement> {
        let zh = self.language.is_chinese();
        let state = &self.composer.attachments;
        let m = &self.composer.mentions;
        if !state.menu && m.results.is_empty() {
            return None;
        }
        let changed = self.inspector.changed_paths();
        if state.menu {
            return Some(self.add_panels(width, left, &changed, p, cx));
        }
        use crate::workspace_view::deck::inspector::preview::toolbar;
        let mut panel = div()
            .id("mention-results")
            .flex()
            .flex_col()
            .map(column::vertical)
            .w_full()
            .track_scroll(&m.scroll)
            .h(self.composer.indicator.height());
        let list_id = m.list_id;
        for (i, path) in m.results.iter().enumerate() {
            let dir = path.ends_with('/');
            let (parent, name) = path
                .trim_end_matches('/')
                .rsplit_once('/')
                .unwrap_or(("", path.trim_end_matches('/')));
            let file = path.clone();
            let owner = self.composer.active.clone();
            let word = m.query.clone();
            let selected = m.selected == i;
            panel = panel.child(
                div()
                    .id(gpui::ElementId::named_usize(format!("mention-{list_id}"), i))
                    .h(px(scroll::ROW))
                    .w_full()
                    .flex_shrink_0()
                    .flex()
                    .items_center()
                    .gap(px(8.))
                    .px(px(10.))
                    .rounded(px(7.))
                    .cursor_pointer()
                    .when(selected, |s| s.bg(p.selected))
                    .active(|s| s.opacity(0.68))
                    .child(if dir {
                        toolbar::folder_icon(p.muted, 16.).into_any_element()
                    } else {
                        toolbar::document_icon(true, p.accent(), 16.).into_any_element()
                    })
                    .child(
                        div()
                            .max_w(px(width * 0.5))
                            .truncate()
                            .font_family("Consolas")
                            .text_size(px(12.))
                            .font_weight(FontWeight::MEDIUM)
                            .text_color(p.ink)
                            .child(format!("{}{}", name, if dir { "/" } else { "" })),
                    )
                    .child(mention_folder(parent.to_owned(), p.tertiary()))
                    .when(changed.contains(path), |s| {
                        s.child(
                            div()
                                .flex_shrink_0()
                                .text_size(px(10.5))
                                .font_weight(FontWeight::MEDIUM)
                                .text_color(rgb(if p.canvas.l < 0.5 { 0xfbbf24 } else { 0xd97706 }))
                                .child(if zh { "已改动" } else { "Changed" }),
                        )
                    })
                    .when(selected, |s| {
                        s.child(
                            p.cap("Tab").flex_shrink_0(),
                        )
                    })
                    .on_click(cx.listener(move |v, _, _, cx| {
                        if !v.composer.attachments.menu
                            && v.composer.active == owner && v.composer.mentions.query == word
                            && v.composer.mentions.list_id == list_id
                        {
                            v.take_mention(&file, cx);
                        }
                    })),
            );
        }
        Some(self.completion_list(width, panel, p, w, cx))
    }

    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn add_menu_state(&self) -> (bool, bool, bool) {
        let a = &self.composer.attachments;
        (a.menu, a.changes, a.selected == Some(Add::All))
    }
}
impl Composer {
    pub(in crate::workspace_view::deck) fn paths_changed(&mut self, remote_listing: bool) {
        if !remote_listing || self.active.as_ref().is_some_and(|dest| dest.key.host.is_some()) {
            self.mentions.invalidate();
        }
    }

    pub(in crate::workspace_view::deck) fn cached_paths(
        &self,
        root: &str,
    ) -> Option<Arc<Vec<String>>> {
        let index = &self.mentions;
        (index.root == root
            && index
                .loaded
                .is_some_and(|t| t.elapsed() < Duration::from_secs(20)))
        .then(|| index.paths.clone())
    }
    fn editor_word(&self) -> Option<&str> {
        let d = self.draft()?;
        if !self.focused || d.pending || d.line.composition_id().is_some() {
            return None;
        }
        query(&d.text)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn the_same_mention_tracks_a_file_across_a_git_or_directory_refresh() {
        let mut m = Mentions {
            query: Some("rs".into()),
            request: Some(Uuid::new_v4()),
            results: vec!["one.rs".into(), "two.rs".into()],
            selected: 1,
            ..Default::default()
        };
        m.invalidate();
        assert!(m.dirty && m.request.is_none());
        let previous = m.results.get(m.selected).cloned();
        m.dismiss();
        m.install(vec!["two.rs".into(), "one.rs".into()], previous);
        assert_eq!(m.selected, 0);
        assert_eq!(m.results[m.selected], "two.rs");
        m.install(vec!["three.rs".into()], Some("removed.rs".into()));
        assert_eq!(m.selected, 0);
    }

    #[test]
    fn hovering_and_keyboard_navigation_keep_the_parent_action_when_returning() {
        let mut menu = Attachments::default();
        assert!(menu.hover(false, &Add::Changes, true));
        assert!(menu.changes && menu.selected.is_none());
        let path = Add::Path("src/view.rs".into());
        assert!(menu.hover(true, &path, true));
        assert_eq!(menu.selected.as_ref(), Some(&path));
        menu.leave_changes();
        assert_eq!(menu.selected, Some(Add::Changes));
        assert!(!menu.hover(true, &path, true));
        assert!(!menu.changes);
        menu.enter_changes(true);
        assert_eq!(menu.selected, Some(Add::All));
        assert!(menu.hover(false, &Add::File, false));
        assert!(!menu.changes && menu.selected.is_none());
    }

    #[test]
    fn attachment_arrows_skip_disabled_items_and_follow_the_file_after_reordering() {
        let mut menu = Attachments::default();
        let mut actions = [
            (Add::Mention, String::new(), true),
            (Add::File, String::new(), false),
            (Add::Changes, String::new(), true),
            (Add::Commands, String::new(), false),
        ];
        menu.step(&actions, "up");
        assert_eq!(menu.selected, Some(Add::Changes));
        menu.step(&actions, "down");
        assert_eq!(menu.selected, Some(Add::Mention));
        menu.step(&actions, "down");
        assert_eq!(menu.selected, Some(Add::Changes));
        actions[1] = (Add::Path("a.rs".into()), String::new(), true);
        actions[2] = (Add::Path("b.rs".into()), String::new(), true);
        menu.step(&actions, "end");
        assert_eq!(menu.selected, Some(Add::Path("b.rs".into())));
        actions.swap(1, 2);
        menu.step(&actions, "down");
        assert_eq!(menu.selected, Some(Add::Path("a.rs".into())));
        menu.step(&actions, "home");
        assert_eq!(menu.selected, Some(Add::Mention));
    }

    #[test]
    fn refreshing_the_file_index_invalidates_old_rankings_but_keeps_the_index() {
        let mut m = Mentions {
            paths: Arc::new(vec!["new.rs".into()]),
            query: Some("rs".into()),
            results: vec!["old.rs".into()],
            request: Some(Uuid::new_v4()),
            selected: 1,
            ..Default::default()
        };
        m.dismiss();
        assert!(m.query.is_none() && m.request.is_none());
        assert!(m.results.is_empty());
        assert_eq!(m.selected, 0);
        assert_eq!(m.paths[0], "new.rs");
    }
    #[test]
    fn mention_folders_keep_the_parent_and_whole_graphemes() {
        let path = "project/tools/🧑‍💻/页面";
        let at = path.find('🧑').unwrap();
        assert_eq!(folder_tail(path, |i| i >= at), "…🧑‍💻/页面");
        assert_eq!(folder_tail(path, |i| i > at), "…/页面");
        assert_eq!(folder_tail(path, |_| false), "…");
    }
    #[test]
    fn mention_boundary_ranking_and_shortcuts_follow_deck() {
        assert_eq!(query("test@example.com"), None);
        assert_eq!(query("see @app/文"), Some("app/文"));
        assert_eq!(query("see @app/文 "), None);
        let items: Vec<_> = [
            "src/DeckConversationView.swift",
            "app/状态.rs",
            "app/",
            "src/",
            "src/child/",
            "doc.txt",
        ]
        .into_iter()
        .map(str::to_string)
        .collect();
        let changes = ["doc.txt".into()];
        let recent = ["app/状态.rs".into()];
        assert_eq!(
            rank("", &items, &changes, &recent),
            ["doc.txt", "app/状态.rs", "app/", "src/"]
        );
        assert_eq!(
            rank("dcv", &items, &changes, &recent),
            ["src/DeckConversationView.swift"]
        );
        assert_eq!(rank("状rs", &items, &changes, &recent), ["app/状态.rs"]);
    }
    #[test]
    fn workspace_walk_omits_generated_trees_and_lists_parent_directories() {
        let dir = tempfile::tempdir().unwrap();
        for name in ["src/parts", "target"] {
            std::fs::create_dir_all(dir.path().join(name)).unwrap();
            std::fs::write(dir.path().join(name).join("a.rs"), b"x").unwrap();
        }
        assert_eq!(
            index(dir.path().to_str().unwrap()),
            ["src/", "src/parts/", "src/parts/a.rs"]
        );
    }
}
