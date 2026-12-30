//! Conversation title, working directory and inline tab rename.
use super::*;
use unicode_segmentation::UnicodeSegmentation;

#[derive(Default)]
pub(super) struct Header {
    pub(super) edit: Option<composer::Draft>,
    blink: settings_line::CaretTimer,
    restore_prompt: bool,
    focused: bool,
    #[cfg(feature = "visual-tests")]
    hit: std::rc::Rc<std::cell::Cell<Option<gpui::Bounds<Pixels>>>>,
}

fn rename_hint(zh: bool, group: bool, pending: bool) -> &'static str {
    match (zh, group, pending) {
        (true, true, _) => "Session 名称",
        (false, true, _) => "Session name",
        (true, false, true) => "标签名称",
        (false, false, true) => "Tab name",
        (true, false, false) => "对话标题",
        (false, false, false) => "Conversation title",
    }
}

fn normalized(text: &str, group: bool) -> Option<String> {
    let value = text.trim();
    let limit = if group { 128 } else { 120 };
    (!value.is_empty()).then(|| value.graphemes(true).take(limit).collect())
}

fn directory(title: &str, cwd: &str, short: &str, host: &str) -> String {
    let (title, cwd, short, host) = (title.trim(), cwd.trim(), short.trim(), host.trim());
    let path =
        activity::abbreviated_path(if short.is_empty() { cwd } else { short }, !host.is_empty());
    let path = path.as_ref();
    if cwd.is_empty()
        || title == cwd
        || title == path
        || (path.graphemes(true).nth(1).is_some() && title.ends_with(path))
    {
        host.to_owned()
    } else if host.is_empty() {
        path.to_owned()
    } else {
        format!("{host}:{path}")
    }
}

fn widths(room: f32, title: f32, path: f32) -> (f32, f32) {
    if path == 0. {
        return (title.min(room), 0.);
    }
    let available = (room - 7.).max(0.);
    let first = if title + path <= available {
        title
    } else {
        title.min(room * 0.6)
    };
    (first, path.min((available - first).max(0.)))
}

struct Content {
    title: String,
    path: String,
    help: String,
    editable: bool,
}

impl Agents {
    fn header_content(&self, row: &Row, cx: &App) -> Content {
        let view = row.window.read(cx).ok();
        let session = view.and_then(|v| {
            v.sessions
                .iter()
                .find(|s| s.id == row.session && s.remote_host_id == row.key.host)
        });
        let pending = self.pending_tab();
        let host = row
            .key
            .host
            .and_then(|id| {
                view.and_then(|v| {
                    v.remote_hosts
                        .iter()
                        .find(|h| h.record.id == id)
                        .map(|h| h.record.label.as_str())
                })
                .or_else(|| pending.and_then(|t| t.host_name.as_deref()))
                .or_else(|| session.and_then(|s| s.remote_host_name.as_deref()))
            })
            .unwrap_or("")
            .trim();
        let zh = self.language.is_chinese();
        let mut title = row.title.clone();
        let (cwd, short, agent, hint) = if let Some(t) = pending {
            let hint = if t.initial_draft || t.busy() {
                ""
            } else if zh {
                "双击可自定义新标签名称"
            } else {
                "Double-click to name the new tab"
            };
            (
                row.directory.clone(),
                t.short_path(&row.directory),
                if t.initial_draft {
                    t.name().to_string()
                } else {
                    String::new()
                },
                hint,
            )
        } else {
            if let Some(label) = session
                .and_then(|s| s.tabs.iter().find(|t| t.id == row.tab))
                .and_then(|t| t.label.as_ref())
            {
                title.clone_from(label);
            }
            let pane = row.pane.upgrade();
            let cwd = pane
                .as_ref()
                .and_then(|p| p.cwd.lock().ok().map(|s| s.clone()))
                .filter(|s| !s.trim().is_empty())
                .or_else(|| session.map(|s| s.cwd.clone()))
                .unwrap_or_default();
            let agent = pane
                .as_ref()
                .and_then(|p| p.agent())
                .and_then(|a| crate::program::display_name(&a.program))
                .map(str::to_string)
                .or_else(|| pane.as_ref()?.program_name.lock().ok().map(|s| s.clone()))
                .unwrap_or_default();
            (
                cwd,
                row.directory.clone(),
                agent,
                if zh {
                    "双击可重命名当前对话"
                } else {
                    "Double-click to rename this conversation"
                },
            )
        };
        let path = directory(&title, &cwd, &short, host);
        let session_name = session.map(|s| s.name.trim()).unwrap_or_else(|| {
            if pending.is_some_and(|t| !t.initial_draft) {
                row.group.trim()
            } else {
                ""
            }
        });
        let identity = [agent.trim(), session_name, host]
            .into_iter()
            .filter(|s| !s.is_empty())
            .collect::<Vec<_>>()
            .join(" · ");
        let full = if host.is_empty() || cwd.trim().is_empty() {
            cwd.trim().to_owned()
        } else {
            format!("{host}:{}", cwd.trim())
        };
        let help = [title.trim(), &identity, &full, hint]
            .into_iter()
            .filter(|s| !s.is_empty())
            .collect::<Vec<_>>()
            .join("\n");
        Content {
            title,
            path,
            help,
            editable: !hint.is_empty(),
        }
    }

    pub(super) fn activate_rename(&mut self, active: bool) {
        if self.header.edit.is_none() {
            return;
        }
        if active {
            if let Some(d) = &self.header.edit {
                d.line.restart_blink();
            }
        } else {
            self.header.blink.stop();
            self.cover_editor();
        }
    }

    pub(super) fn drop_rename_input(&mut self) {
        if self.header.edit.is_some() {
            self.cover_editor();
        }
        self.header.edit = None;
        self.header.focused = false;
        self.header.blink.stop();
    }

    // The sidebar is painted before the conversation title. Both editors
    // must use the current focus state and share exactly one blink timer.
    pub(super) fn prepare_rename(&mut self, w: &Window, cx: &mut Context<Self>) {
        self.header.focused = self.header.edit.is_some()
            && !self.thread.child.open()
            && !self.gallery.showing()
            && !self.folder_sheet_visible()
            && !self.permission_menu_open()
            && self.side.filter_editor().is_none();
        let next = self
            .header
            .edit
            .as_ref()
            .filter(|_| self.header.focused && w.is_window_active())
            .and_then(|d| d.line.caret_phase().1);
        self.header.blink.schedule(next, cx);
    }

    pub(super) fn start_rename(&mut self, title: String, w: &mut Window, cx: &mut Context<Self>) {
        self.cover_editor();
        self.dismiss_footer();
        self.pending.cancel_check();
        self.header.restore_prompt = self.composer.focused;
        self.composer.blur();
        self.inspector.blur();
        self.drawer.blur();
        self.focus.focus(w);
        let mut field = composer::Draft::filter();
        field.text = title;
        field.line.focus(&field.text, true);
        self.header.edit = Some(field);
        cx.notify();
    }

    pub(super) fn rename_editor(
        &self,
        width: Option<f32>,
        p: Palette,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        let d = self.header.edit.as_ref().unwrap();
        let theme = p.editor_theme(self.theme);
        let focus = self.focus.clone();
        let target = cx.entity();
        let group = width.is_none() && self.renaming_session();
        let hint = if width.is_none() {
            let pending = self
                .rename_target()
                .is_some_and(|(row, _)| self.pending.contains(row.key));
            rename_hint(self.language.is_chinese(), group, pending)
        } else {
            ""
        };
        let size = if group {
            11.
        } else if width.is_none() {
            13.
        } else {
            12.
        };
        div()
            .id("deck-rename")
            .occlude()
            .relative()
            .when_some(width, |b, width| {
                b.w(px(width))
                    .ml(px(-6.))
                    .px(px(5.))
                    .rounded(px(6.))
                    .border_1()
                    .border_color(p.accent())
                    .bg(p.card())
            })
            .when(width.is_none(), |b| b.flex_1().min_w_0())
            .when(group, |b| b.font_weight(FontWeight::MEDIUM))
            .h(px(if group { 18. } else { 24. }))
            .flex()
            .items_center()
            .cursor_text()
            .child(
                div()
                    .relative()
                    .flex_1()
                    .min_w_0()
                    .h(px(18.))
                    .child(d.line.field(
                        &d.text,
                        hint,
                        self.header.focused,
                        false,
                        false,
                        size,
                        theme,
                    ))
                    .child(
                        gpui::canvas(
                            |_, _, _| (),
                            move |b, _, w, cx| {
                                w.handle_input(&focus, ElementInputHandler::new(b, target), cx)
                            },
                        )
                        .absolute()
                        .inset_0(),
                    ),
            )
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(|v, e: &MouseDownEvent, w, cx| {
                    v.focus.focus(w);
                    if let Some(d) = &mut v.header.edit {
                        d.line.down(&d.text, e);
                    }
                    cx.notify();
                    cx.stop_propagation();
                }),
            )
            .on_mouse_down_out(cx.listener(|v, _, _, cx| {
                v.clear_rename();
                cx.notify();
            }))
            .into_any_element()
    }

    fn save_header(&mut self, text: &str, cx: &mut Context<Self>) {
        let Some((row, group)) = self.rename_target() else {
            return;
        };
        let Some(title) = normalized(text, group) else {
            return;
        };
        if group && self.draft_session(&row, cx) {
            self.rename_draft_session(&row, &title, cx);
            return;
        }
        if group {
            let _ = row.window.update(cx, |owner, _, cx| {
                if owner
                    .sessions
                    .iter()
                    .any(|s| s.id == row.session && s.remote_host_id == row.key.host)
                {
                    owner.save_session_label(row.session, &title);
                    cx.notify();
                }
            });
            self.sync(cx);
            return;
        }
        if self.pending.contains(row.key) {
            self.rename_pending(row.key, title, cx);
            return;
        }
        // The main window may have switched sessions or replaced a pane while editing.
        let _ = row.window.update(cx, |owner, _, cx| {
            let valid = owner.sessions.iter().any(|s| {
                s.id == row.session
                    && s.remote_host_id == row.key.host
                    && s.panes
                        .get(&row.key.pane)
                        .is_some_and(|p| row.pane.ptr_eq(&Arc::downgrade(p)))
                    && s.tabs
                        .iter()
                        .any(|t| t.id == row.tab && t.pane_ids().contains(&row.key.pane))
            });
            if valid {
                owner.save_session_title(row.session, ValuePage::Tab(row.tab), title);
                cx.notify();
            }
        });
        self.sync(cx);
    }

    pub(super) fn header_key(
        &mut self,
        e: &KeyDownEvent,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> bool {
        if self.header.edit.is_none() {
            return false;
        }
        #[cfg(windows)]
        crate::terminal::ime::finish_if_ended(self, w, cx);
        let d = self.header.edit.as_mut().unwrap();
        if d.line.composition_id().is_some() {
            return true;
        }
        match e.keystroke.key.as_str() {
            "escape" | "enter" => {
                let value = self.header.edit.take().unwrap().text;
                if e.keystroke.key == "enter" {
                    self.save_header(&value, cx);
                }
                self.clear_rename();
                self.composer.focused = self.header.restore_prompt;
            }
            _ => {
                if d.line.key(&mut d.text, &e.keystroke, false, cx).is_none() {
                    return true;
                }
            }
        }
        cx.stop_propagation();
        cx.notify();
        true
    }

    pub(super) fn draw_header(
        &mut self,
        total: f32,
        width: f32,
        right: f32,
        p: Palette,
        w: &Window,
        cx: &mut Context<Self>,
    ) -> (gpui::Div, gpui::Div) {
        let left = (width + 10.).max(134.);
        let room = (total - right - left - 23. - 10. - 22. - 7.).max(0.);
        let mut bar = div()
            .absolute()
            .left(px(left))
            .top(px(12.))
            .h(px(26.))
            .flex()
            .items_center()
            .gap(px(7.))
            .text_size(px(12.))
            .text_color(p.ink)
            .font_weight(FontWeight::NORMAL);
        let mut tools = div().absolute().right(px(right + 7.)).top(px(14.));
        let Some(row) = self.current() else {
            return (bar, tools);
        };
        bar = bar.child(self.conversation_tile(row, true, p));
        if self.header.edit.is_some() && !self.side_renaming() {
            bar = bar.child(self.rename_editor(Some((room + 6.).min(292.)), p, cx));
        } else {
            let Content {
                title,
                path,
                help,
                editable,
            } = self.header_content(row, cx);
            let measure = |s: &str, size: f32| {
                if s.is_empty() {
                    return 0.;
                }
                let run = gpui::TextRun {
                    len: s.len(),
                    font: w.text_style().font(),
                    color: gpui::black(),
                    background_color: None,
                    underline: None,
                    strikethrough: None,
                };
                f32::from(
                    w.text_system()
                        .shape_line(s.to_owned().into(), px(size), &[run], None)
                        .width,
                )
                .ceil()
            };
            let (first, second) = widths(room, measure(&title, 12.), measure(&path, 11.));
            let label = div()
                .id("deck-title")
                .occlude()
                .relative()
                .w(px(first))
                .truncate()
                .child(title.clone())
                .on_mouse_down(
                    MouseButton::Left,
                    cx.listener(move |v, e: &MouseDownEvent, w, cx| {
                        cx.stop_propagation();
                        if e.click_count != 2 || !editable {
                            return;
                        }
                        v.start_rename(title.clone(), w, cx);
                    }),
                );
            #[cfg(feature = "visual-tests")]
            let label = {
                let hit = self.header.hit.clone();
                label.child(
                    gpui::canvas(|_, _, _| (), move |b, _, _, _| hit.set(Some(b)))
                        .absolute()
                        .inset_0(),
                )
            };
            bar = bar.child(
                div()
                    .id("deck-heading")
                    .flex()
                    .gap(px(7.))
                    .items_center()
                    .child(label)
                    .when(second > 0., |el| {
                        el.child(
                            div()
                                .w(px(second))
                                .whitespace_nowrap()
                                .overflow_hidden()
                                .text_size(px(11.))
                                .text_color(p.ink.opacity(0.6))
                                .child(caption::middle_label(w, &path, 11., second)),
                        )
                    })
                    .deck_help(help.clone()),
            );
        }
        let zh = self.language.is_chinese();
        if !self.pending_tab().is_some_and(|t| t.initial_draft) {
            let pending = self.pending_tab().is_some();
            let selected = !pending && self.inspector.visible;
            let help = match (pending, zh) {
                (true, true) => "关闭当前标签页 (Ctrl+W)",
                (true, false) => "Close tab (Ctrl+W)",
                (false, true) => "切换右侧变更与文件面板 (Ctrl+D)",
                (false, false) => "Toggle changes and files (Ctrl+D)",
            };
            let color = if selected {
                p.accent().opacity(0.77)
            } else {
                p.ink.opacity(0.5)
            };
            tools = tools.child(
                div()
                    .id("deck-header-action")
                    .group("deck-header-action")
                    .size(px(22.))
                    .rounded_full()
                    .occlude()
                    .flex()
                    .items_center()
                    .justify_center()
                    .when(selected, |d| d.bg(p.accent().opacity(0.06)))
                    .when(!selected, |d| d.hover(move |s| s.bg(p.ink.opacity(0.04))))
                    .child(
                        div()
                            .flex()
                            .when(!selected, |d| {
                                d.opacity(0.7)
                                    .group_hover("deck-header-action", |s| s.opacity(1.))
                            })
                            .child(crate::chrome::toolbar::sized_glyph(
                                if pending { "close-pane" } else { "◨" },
                                color,
                                false,
                                if pending { 18. } else { 14. },
                            )),
                    )
                    .deck_help(help)
                    .on_click(cx.listener(move |v, _, _, cx| {
                        if pending {
                            v.close_current_pending(cx)
                        } else {
                            v.toggle_inspector(cx)
                        }
                    })),
            );
        }
        (bar, tools)
    }
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn rename_sample(
        &self,
        w: &Window,
    ) -> (String, std::ops::Range<usize>, f32, f32, bool) {
        let d = self.header.edit.as_ref().expect("rename field is open");
        let rect = d.line.label_rect(1, false);
        let range = d.line.platform_selection(&d.text).range;
        assert!(self.header.focused && self.side.filter_editor().is_none());
        assert_eq!(
            self.header.blink.armed(),
            w.is_window_active() && d.line.caret_phase().1.is_some()
        );
        (
            d.text.clone(),
            range,
            rect.left().into(),
            rect.center().y.into(),
            w.is_window_active(),
        )
    }

    #[cfg(feature = "visual-tests")]
    pub(in crate::workspace_view) fn header_sample(
        &self,
        cx: &App,
    ) -> (f32, f32, String, String, bool) {
        let b = self.header.hit.get().unwrap().center();
        let data = self.header_content(self.current().unwrap(), cx);
        (
            b.x.into(),
            b.y.into(),
            data.title,
            data.path,
            self.header.edit.is_some(),
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn remote_header_uses_the_same_home_as_the_sidebar() {
        assert_eq!(
            directory("Code", "/home/a/src", "/home/a/src", "Lab"),
            "Lab:~/src"
        );
        assert_eq!(
            directory("Code ~/src", "/home/a/src", "/home/a/src", "Lab"),
            "Lab"
        );
        assert_eq!(directory("Code", "/root/src", "", ""), "/root/src");
    }

    #[test]
    fn inline_placeholders_follow_the_rename_target_and_language() {
        for pending in [true, false] {
            assert_eq!(rename_hint(true, true, pending), "Session 名称");
            assert_eq!(rename_hint(false, true, pending), "Session name");
        }
        assert_eq!(rename_hint(true, false, false), "对话标题");
        assert_eq!(rename_hint(true, false, true), "标签名称");
        assert_eq!(rename_hint(false, false, false), "Conversation title");
        assert_eq!(rename_hint(false, false, true), "Tab name");
    }

    #[test]
    fn remote_path_keeps_host_when_directory_repeats_title() {
        assert_eq!(
            directory("Editor ~/src", "/home/u/src", "~/src", " Studio "),
            "Studio"
        );
        assert_eq!(
            directory("term", " /home/u/src ", " ~/src ", "Studio"),
            "Studio:~/src"
        );
        assert_eq!(directory("a/", "/", "/", ""), "/");
        assert_eq!(directory("Foo", " ", "~", "host"), "host");
        assert_eq!(directory("/home/u/src", "/home/u/src", "~/src", ""), "");
    }
    #[test]
    fn title_and_path_share_the_header_only_when_needed() {
        assert_eq!(widths(200., 155., 35.), (155., 35.));
        assert_eq!(widths(100., 155., 0.), (100., 0.));
        let (a, b) = widths(100., 100., 50.);
        assert!((a - 60.).abs() < 0.01 && (b - 33.).abs() < 0.01);
        assert_eq!(widths(100., 20., 150.), (20., 73.));
    }
    #[test]
    fn renamed_label_trims_and_preserves_composed_characters() {
        assert_eq!(normalized(" \n ", true), None);
        assert_eq!(normalized("  工作区  ", true).as_deref(), Some("工作区"));
        let name = "👩‍💻".repeat(120);
        assert_eq!(normalized(&format!("{name}!"), false), Some(name));
        let session = "👩‍💻".repeat(128);
        assert_eq!(normalized(&format!(" {session}! "), true), Some(session));
    }
}
