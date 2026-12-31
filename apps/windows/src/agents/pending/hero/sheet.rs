//! Host-scoped path picker and retry sheet for a held first message.
use super::*;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Issue {
    Missing,
    File,
    Unreadable,
    Creation,
}
#[derive(Debug)]
pub(in crate::workspace_view::deck::pending) struct Problem {
    path: String,
    kind: Issue,
}
fn inspect(data: &Value, typed: &str) -> Result<String, Problem> {
    let path = data["path"]
        .as_str()
        .filter(|s| !s.is_empty())
        .unwrap_or(typed)
        .to_owned();
    let kind = if data["exists"] == false {
        Issue::Missing
    } else if data["is_dir"] == false {
        Issue::File
    } else if data["readable"] == false {
        Issue::Unreadable
    } else {
        return Ok(path);
    };
    Err(Problem { path, kind })
}
pub(in crate::workspace_view::deck::pending) async fn check_directory(
    client: &FugueClient,
    typed: &str,
) -> Result<String, Problem> {
    // Old servers can still launch with a raw path. A rejected launch is
    // never retried implicitly after an ambiguous transport failure.
    if client.supports_host_folders() {
        if let Ok(data) = client
            .call_rpc_async("fs.dir_info", json!({"path":typed}))
            .await
        {
            return inspect(&data, typed);
        }
    }
    Ok(typed.to_owned())
}
fn split_query(raw: &str) -> Option<(&str, &str)> {
    let s = raw.trim();
    if s == "~" {
        return Some(("~/", ""));
    }
    if s.chars().any(char::is_control) {
        return None;
    }
    let i = if win(s) || s.starts_with("~\\") {
        s.rfind(['\\', '/'])
    } else {
        s.rfind('/')
    }?;
    Some(s.split_at(i + 1))
}
fn children(parent: &str, data: &Value) -> Vec<String> {
    let sep = if parent.ends_with('\\') { '\\' } else { '/' };
    data["dirs"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .filter(|name| {
            !matches!(*name, "" | "." | "..")
                && !name.contains('/')
                && !name.chars().any(char::is_control)
        })
        .take(50)
        .map(|name| format!("{parent}{name}{sep}"))
        .collect()
}
fn filter_recent(typed: &str, items: impl Iterator<Item = String>) -> Vec<String> {
    let needle = typed.trim().to_lowercase();
    let mut seen = HashSet::new();
    items
        .filter(|s| {
            !s.is_empty()
                && !s.chars().any(char::is_control)
                && s != typed
                && (matches!(needle.as_str(), "" | "~/" | "~\\")
                    || s.to_lowercase().contains(&needle))
                && seen.insert(normalized(s))
        })
        .take(8)
        .collect()
}
// Preserve the leaf when several suggestions have a long shared prefix.
fn suggestion_label(w: &Window, text: &str, width: f32) -> String {
    use unicode_segmentation::UnicodeSegmentation;
    let mut font = w.text_style().font();
    font.family = "Consolas".into();
    let shape = |s: &str| {
        let run = gpui::TextRun {
            len: s.len(),
            font: font.clone(),
            color: gpui::black(),
            background_color: None,
            underline: None,
            strikethrough: None,
        };
        w.text_system()
            .shape_line(s.to_owned().into(), px(12.), &[run], None)
    };
    let full = shape(text);
    if full.width <= px(width) {
        return text.to_owned();
    }
    let available = px(width - 2.) - shape("…").width;
    let start = text
        .grapheme_indices(true)
        .map(|(i, _)| i)
        .find(|&i| full.width - full.x_for_index(i) <= available)
        .unwrap_or(text.len());
    format!("…{}", &text[start..])
}
fn highlight(current: Option<usize>, count: usize, down: bool) -> Option<usize> {
    if count == 0 {
        return None;
    }
    if down {
        Some(current.map_or(0, |i| i + 1).min(count - 1))
    } else {
        current
            .and_then(|i| i.checked_sub(1))
            .filter(|&i| i < count)
    }
}
impl Folders {
    pub(in crate::workspace_view::deck::pending) fn has_problem(&self) -> bool {
        self.problem.is_some()
    }
}
impl Agents {
    pub(in crate::workspace_view::deck::pending) fn present_problem(
        &mut self,
        issue: Problem,
        cx: &mut Context<Self>,
    ) {
        self.cover_editor();
        self.pending.end_edit();
        self.composer.blur();
        self.pending.folders.problem = Some(issue);
        self.pending.folders.opened = Some(Instant::now());
        cx.notify();
    }
    pub(in crate::workspace_view::deck::pending) fn show_directory(
        &mut self,
        retry: bool,
        cx: &mut Context<Self>,
    ) {
        let Some(t) = self.pending_tab() else { return };
        let mut d = composer::Draft::filter();
        d.text = if t.row.directory.is_empty() {
            "~/".into()
        } else {
            t.short_path(&t.row.directory)
        };
        d.line.focus(&d.text, false);
        self.cover_editor();
        self.pending.end_edit();
        self.pending.folders.retry = retry;
        self.pending.folders.opened = Some(Instant::now());
        self.composer.blur();
        self.pending.edit = Some(d);
        cx.notify();
    }
    fn refresh_completions(&mut self, cx: &mut Context<Self>) {
        let Some(d) = self.pending.edit.as_ref() else {
            return;
        };
        if d.line.composition_id().is_some() || self.pending.folders.query.as_ref() == Some(&d.text)
        {
            return;
        }
        let query = d.text.clone();
        let f = &mut self.pending.folders;
        f.query = Some(query.clone());
        f.highlighted = None;
        f.completions.clear();
        f.scroll = ScrollHandle::default();
        f.generation = f.generation.wrapping_add(1);
        let generation = f.generation;
        let Some((parent, prefix)) = split_query(&query) else {
            return;
        };
        let (parent, prefix) = (parent.to_owned(), prefix.to_owned());
        let Some(t) = self.pending_tab() else { return };
        let key = t.row.key;
        let Some(client) = t.target().filter(|c| c.supports_host_folders()) else {
            return;
        };
        cx.spawn(async move |weak, cx| {
            cx.background_executor()
                .timer(Duration::from_millis(120))
                .await;
            let current = |v: &Self| {
                v.selection == Some(key)
                    && v.pending.folders.generation == generation
                    && v.pending
                        .edit
                        .as_ref()
                        .is_some_and(|d| d.text == query && d.line.composition_id().is_none())
                    && v.pending_tab()
                        .and_then(Tab::target)
                        .is_some_and(|c| Arc::ptr_eq(&c, &client))
            };
            if !weak.update(cx, |v, _| current(v)).unwrap_or(false) {
                return;
            }
            let worker = client.clone();
            let paths = crate::remote::runtime()
                .spawn(async move {
                    let data = worker
                        .call_rpc_async(
                            "fs.list_dirs",
                            json!({"path":parent,"prefix":prefix,"limit":50}),
                        )
                        .await
                        .ok()?;
                    Some(children(&parent, &data))
                })
                .await
                .ok()
                .flatten()
                .unwrap_or_default();
            let _ = weak.update(cx, |v, cx| {
                if current(v) {
                    let f = &mut v.pending.folders;
                    f.completions = paths.into_iter().filter(|s| s != &query).collect();
                    f.highlighted = None;
                    f.scroll = ScrollHandle::default();
                    cx.notify();
                }
            });
        })
        .detach();
    }
    fn suggestions(&self, cx: &App) -> Vec<String> {
        let Some(d) = &self.pending.edit else {
            return vec![];
        };
        if d.line.composition_id().is_some() {
            return vec![];
        }
        let f = &self.pending.folders;
        if f.query.as_ref() == Some(&d.text) && !f.completions.is_empty() {
            return f.completions.clone();
        }
        let Some(t) = self.pending_tab() else {
            return vec![];
        };
        filter_recent(
            &d.text,
            self.folder_rows(Source::Head, cx)
                .into_iter()
                .filter_map(|item| match item {
                    Choice::Folder(s) => Some(t.short_path(&s)),
                    _ => None,
                }),
        )
    }
    fn take_path(&mut self, text: String, cx: &mut Context<Self>) {
        if let Some(d) = &mut self.pending.edit {
            d.text = text;
            d.line.focus(&d.text, false);
            self.pending.folders.highlighted = None;
            cx.notify();
        }
    }
    fn confirm_path(&mut self, cx: &mut Context<Self>) {
        let Some(d) = &self.pending.edit else { return };
        let picked = self
            .pending
            .folders
            .highlighted
            .and_then(|i| self.suggestions(cx).get(i).cloned());
        let path = picked.as_deref().unwrap_or(&d.text).trim().to_owned();
        if path.is_empty() || path.chars().any(char::is_control) {
            return;
        }
        let retry = self.pending.folders.retry;
        if let Some(t) = self.selection.and_then(|key| self.pending.tab_mut(key)) {
            t.row.directory = path;
        }
        self.close_folders(cx);
        self.sync(cx);
        if retry {
            self.start_pending(cx);
        }
    }
    pub(in crate::workspace_view::deck::pending) fn sheet_key(
        &mut self,
        e: &KeyDownEvent,
        cx: &mut Context<Self>,
    ) -> bool {
        match e.keystroke.key.as_str() {
            "escape" => self.close_folders(cx),
            "enter" => {
                if !e.is_held {
                    self.confirm_path(cx)
                }
            }
            "tab" => {
                let index = self.pending.folders.highlighted.unwrap_or(0);
                if let Some(item) = self.suggestions(cx).get(index) {
                    self.take_path(item.clone(), cx);
                }
            }
            "up" | "down" => {
                let count = self.suggestions(cx).len();
                let f = &mut self.pending.folders;
                f.highlighted = highlight(f.highlighted, count, e.keystroke.key == "down");
                if let Some(i) = f.highlighted {
                    f.scroll.scroll_to_item(i);
                }
            }
            _ => return false,
        }
        true
    }
    pub(super) fn problem_key(&mut self, e: &KeyDownEvent, cx: &mut Context<Self>) -> bool {
        if !e.is_held {
            match e.keystroke.key.as_str() {
                "escape" => self.close_folders(cx),
                "enter" => self.primary_folder_action(cx),
                _ => {}
            }
        }
        cx.stop_propagation();
        true
    }
    fn primary_folder_action(&mut self, cx: &mut Context<Self>) {
        if self.pending.folders.creating.is_some() {
            return;
        }
        let Some(issue) = &self.pending.folders.problem else {
            self.confirm_path(cx);
            return;
        };
        if issue.kind != Issue::Missing {
            self.show_directory(true, cx);
            return;
        }
        let path = issue.path.clone();
        let Some(tab) = self.pending_tab() else {
            return;
        };
        let key = tab.row.key;
        let Some(client) = tab.target() else {
            self.close_folders(cx);
            return;
        };
        let id = Uuid::new_v4();
        self.pending.folders.creating = Some(id);
        cx.notify();
        let peer = client.clone();
        let task = crate::remote::runtime().spawn(async move {
            peer.call_rpc_async("fs.make_dir", json!({"path":path}))
                .await
        });
        cx.spawn(async move |weak, cx| {
            let data = task.await.ok().and_then(Result::ok);
            let _ = weak.update(cx, |v, cx| {
                if v.selection != Some(key) || v.pending.folders.creating != Some(id) {
                    return;
                }
                v.pending.folders.creating = None;
                let same = v
                    .pending_tab()
                    .and_then(Tab::target)
                    .is_some_and(|c| Arc::ptr_eq(&client, &c));
                if same && data.as_ref().is_some_and(|d| d["is_dir"] == true) {
                    let made = data
                        .as_ref()
                        .and_then(|d| d["path"].as_str())
                        .filter(|s| !s.is_empty())
                        .map(str::to_owned);
                    v.close_folders(cx);
                    v.send_pending(made, cx);
                } else if let Some(p) = v.pending.folders.problem.as_mut() {
                    p.kind = Issue::Creation;
                    cx.notify();
                }
            });
        })
        .detach();
    }

    pub(super) fn folder_sheet(
        &mut self,
        p: Palette,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<gpui::AnyElement> {
        self.refresh_completions(cx);
        let zh = self.language.is_chinese();
        let t = self.pending_tab()?;
        let name = t.host_name.clone().unwrap_or_else(|| {
            if zh {
                "本机 Windows"
            } else {
                "Local Windows"
            }
            .into()
        });
        let f = &self.pending.folders;
        let busy = f.creating.is_some();
        let problem = f.problem.as_ref();
        let missing = problem.is_some_and(|s| s.kind == Issue::Missing);
        let width = (if problem.is_some() { 440_f32 } else { 480_f32 })
            .min(f32::from(w.viewport_size().width) - 24.);
        let age = f.opened.map_or(1., |at| at.elapsed().as_secs_f32() / 0.18);
        let progress = if self.motion == Motion::Off || crate::config::reduce_motion() {
            1.
        } else {
            Motion::ease_in_out(age.min(1.))
        };
        if progress < 1. {
            w.request_animation_frame();
        }
        let mut box_ = div()
            .id("folder-sheet")
            .w(px(width))
            .p(px(20.))
            .rounded(px(14.))
            .bg(p.raised())
            .text_color(p.ink)
            .text_size(px(12.))
            .line_height(px(17.))
            .border_1()
            .border_color(p.ink.opacity(0.12))
            .shadow_lg()
            .flex()
            .flex_col()
            .gap(px(if problem.is_some() { 14. } else { 12. }))
            .occlude()
            .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation());
        let title = div()
            .text_size(px(15.))
            .line_height(px(20.))
            .font_weight(FontWeight::SEMIBOLD);
        let edit = if zh { "修改路径" } else { "Edit Path" };
        let (primary, enabled) = if let Some(issue) = problem {
            let (header, detail) = match (zh, issue.kind) {
                (true, Issue::Missing) => (
                    format!("文件夹在 {name} 上不存在"),
                    "创建这个文件夹并继续，或修改路径。",
                ),
                (false, Issue::Missing) => (
                    format!("Folder not found on {name}"),
                    "Create this folder to continue, or edit the path.",
                ),
                (true, Issue::File) => (
                    format!("{name} 上的路径不是文件夹"),
                    "请选择一个文件夹再继续。",
                ),
                (false, Issue::File) => (
                    format!("Not a folder on {name}"),
                    "Choose a directory to continue.",
                ),
                (true, Issue::Unreadable) => (
                    format!("无法读取 {name} 上的文件夹"),
                    "请检查访问权限或修改路径。",
                ),
                (false, Issue::Unreadable) => (
                    format!("Cannot read folder on {name}"),
                    "Check access or edit the folder path.",
                ),
                (true, Issue::Creation) => (
                    format!("无法在 {name} 上创建文件夹"),
                    "请检查主机连接、路径和写入权限。",
                ),
                (false, Issue::Creation) => (
                    format!("Could not create folder on {name}"),
                    "Check the connection, path and write permissions.",
                ),
            };
            box_ = box_
                .child(
                    div()
                        .flex()
                        .gap(px(8.))
                        .items_center()
                        .child(path_browser::icon(true, gpui::rgb(0xda9518).into()))
                        .child(title.child(header)),
                )
                .child(
                    div()
                        .bg(p.card())
                        .px(px(10.))
                        .py(px(7.))
                        .text_size(px(12.5))
                        .font_family("Consolas")
                        .border_1()
                        .border_color(p.ink.opacity(0.1))
                        .rounded(px(8.))
                        .child(inspector::context::path_label(
                            w,
                            &t.short_path(&issue.path),
                            (width - 70.) * 2.3,
                        )),
                )
                .child(div().text_color(p.muted).child(detail));
            (
                match (busy, missing, zh) {
                    (true, _, true) => "创建中…",
                    (true, _, false) => "Creating…",
                    (_, true, true) => "创建并打开",
                    (_, true, false) => "Create and Open",
                    _ => edit,
                },
                !busy,
            )
        } else {
            let d = self.pending.edit.as_ref()?;
            let items = self.suggestions(cx);
            box_ = box_
                .child(
                    div()
                        .flex()
                        .flex_col()
                        .gap(px(3.))
                        .child(title.child(if zh { "打开文件夹" } else { "Open Folder" }))
                        .child(
                            div()
                                .flex()
                                .items_center()
                                .gap(px(5.))
                                .text_color(p.muted)
                                .child(crate::chrome::pane_symbol(
                                    if t.row.key.host.is_some() {
                                        "globe"
                                    } else {
                                        "folder"
                                    },
                                    p.muted,
                                ))
                                .child(name.clone()),
                        ),
                )
                .child(self.directory_bar(p, cx));
            if !items.is_empty() {
                let mut list = div()
                    .id("host-completions")
                    .flex()
                    .flex_col()
                    .overflow_y_scroll()
                    .track_scroll(&f.scroll)
                    .max_h(px(
                        (f32::from(w.viewport_size().height) - 278.).clamp(50., 250.)
                    ));
                for (i, item) in items.into_iter().enumerate() {
                    list = list.child(
                        div()
                            .id(("host-dir", i))
                            .flex()
                            .items_center()
                            .gap(px(7.))
                            .rounded(px(6.))
                            .flex_shrink_0()
                            .px(px(9.))
                            .h(px(25.))
                            .when(f.highlighted == Some(i), |s| s.bg(p.selected))
                            .hover(move |s| s.bg(p.hover))
                            .child(path_browser::icon(true, p.tertiary()))
                            .child(
                                div()
                                    .min_w_0()
                                    .truncate()
                                    .font_family("Consolas")
                                    .child(suggestion_label(w, &item, width - 100.)),
                            )
                            .on_click(
                                cx.listener(move |v, _, _, cx| v.take_path(item.clone(), cx)),
                            ),
                    );
                }
                box_ = box_.child(
                    div()
                        .bg(p.card())
                        .rounded(px(8.))
                        .border_1()
                        .border_color(p.ink.opacity(0.1))
                        .p(px(4.))
                        .child(list),
                );
            }
            let legacy =
                t.row.key.host.is_some() && !t.target().is_some_and(|c| c.supports_host_folders());
            let hint = match (legacy, zh) {
                (true, true) => {
                    "这台主机的 fugue-server 不支持文件夹补全，路径将按原样使用。".to_string()
                }
                (true, false) => {
                    "This server has no folder completion. The path will be used as typed.".into()
                }
                (_, true) => format!("Tab 补全，Return 确定，Esc 取消。~ 是 {name} 上的主目录。"),
                _ => format!(
                    "Tab to complete, Enter to confirm, Esc to cancel. ~ is home on {name}."
                ),
            };
            box_ = box_.child(
                div()
                    .text_size(px(11.))
                    .text_color(p.tertiary())
                    .child(hint),
            );
            (
                if zh { "确定" } else { "OK" },
                !d.text.trim().is_empty() || f.highlighted.is_some(),
            )
        };
        let button = |id: &'static str, label: &'static str| {
            div()
                .id(id)
                .h(px(29.))
                .px(px(14.))
                .rounded(px(7.))
                .flex()
                .items_center()
                .justify_center()
                .text_size(px(12.5))
                .font_weight(FontWeight::MEDIUM)
                .child(label)
        };
        box_ = box_.child(
            div()
                .flex()
                .items_center()
                .gap(px(10.))
                .child(div().flex_1())
                .child(
                    button("folder-cancel", if zh { "取消" } else { "Cancel" })
                        .hover(move |s| s.bg(p.hover))
                        .on_click(cx.listener(|v, _, _, cx| v.close_folders(cx))),
                )
                .when(missing && !busy, |s| {
                    s.child(
                        button("folder-edit", edit)
                            .hover(move |s| s.bg(p.hover))
                            .on_click(cx.listener(|v, _, _, cx| v.show_directory(true, cx))),
                    )
                })
                .child(
                    button("folder-confirm", primary)
                        .bg(p.accent())
                        .text_color(gpui::white())
                        .when(!enabled, |s| s.opacity(0.4))
                        .when(enabled, |s| {
                            s.hover(|s| s.opacity(0.85))
                                .on_click(cx.listener(|v, _, _, cx| v.primary_folder_action(cx)))
                        }),
                ),
        );
        Some(
            div()
                .id("host-folder-modal")
                .absolute()
                .inset_0()
                .occlude()
                .flex()
                .items_center()
                .justify_center()
                .opacity(progress)
                .pb(px((1. - progress) * 20.))
                .bg(hsla(0., 0., 0., 0.21))
                .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation())
                .on_mouse_down(MouseButton::Right, |_, _, cx| cx.stop_propagation())
                .child(box_)
                .into_any_element(),
        )
    }
}
#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl Agents {
    pub(in crate::workspace_view) fn path_state(
        &self,
        cx: &App,
    ) -> (Option<Uuid>, Option<String>, Vec<String>, String, bool) {
        (
            self.selection.and_then(|s| s.host),
            self.pending.edit.as_ref().map(|d| d.text.clone()),
            self.suggestions(cx),
            self.pending
                .folders
                .problem
                .as_ref()
                .map_or_else(String::new, |p| format!("{:?}", p.kind)),
            self.pending_tab().is_some_and(|t| t.can_send()),
        )
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn complete_from_host_and_preserve_the_typed_root() {
        assert_eq!(split_query("~"), Some(("~/", "")));
        assert_eq!(
            split_query(" ~/some dir/Pro "),
            Some(("~/some dir/", "Pro"))
        );
        assert_eq!(split_query(r"~\Sub\Doc"), Some((r"~\Sub\", "Doc")));
        assert_eq!(split_query(r"/src/a\b"), Some(("/src/", r"a\b")));
        assert_eq!(split_query("Docs"), None);
        let value = json!({"dirs":["src","工作","..","bad/name"]});
        assert_eq!(children("~/", &value), ["~/src/", "~/工作/"]);
        assert_eq!(children(r"C:\", &value), [r"C:\src\", r"C:\工作\"]);
    }
    #[test]
    fn arrow_navigation_returns_to_unselected_and_recents_ignore_case() {
        assert_eq!(highlight(None, 3, true), Some(0));
        assert_eq!(highlight(Some(0), 3, false), None);
        assert_eq!(highlight(Some(2), 3, true), Some(2));
        assert_eq!(highlight(Some(0), 0, true), None);
        assert_eq!(
            filter_recent(
                "work",
                ["~/Network", "~/Dev", "~/WORK/app"]
                    .map(String::from)
                    .into_iter()
            ),
            ["~/Network", "~/WORK/app"]
        );
    }
    #[test]
    fn missing_file_and_unreadable_have_distinct_actions() {
        for (info, kind) in [
            (json!({"exists":false,"is_dir":false}), Issue::Missing),
            (json!({"exists":true,"is_dir":false}), Issue::File),
            (json!({"is_dir":true,"readable":false}), Issue::Unreadable),
        ] {
            assert_eq!(inspect(&info, "~/code").unwrap_err().kind, kind);
        }
        assert_eq!(
            inspect(
                &json!({"path":"/srv/home/code","is_dir":true,"readable":true}),
                "~/code"
            )
            .unwrap(),
            "/srv/home/code"
        );
    }
}
