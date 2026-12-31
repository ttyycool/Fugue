mod binding_menu;
mod alert;
use super::*;
use crate::shortcuts::{label, stroke, Action, Bindings, Conflict, Edit, Recording};

enum RecorderIcon {
    Add,
    Clear,
    Undo,
}

fn recorder_icon(icon: RecorderIcon, ink: gpui::Hsla) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |bounds, _, window, _| {
            let p = |x, y| bounds.origin + gpui::point(px(x), px(y));
            let mut path = gpui::PathBuilder::stroke(px(1.45));
            match icon {
                RecorderIcon::Add => {
                    path.move_to(p(3., 7.));
                    path.line_to(p(11., 7.));
                    path.move_to(p(7., 3.));
                    path.line_to(p(7., 11.));
                }
                RecorderIcon::Clear => {
                    path.move_to(p(4.2, 4.2));
                    path.line_to(p(9.8, 9.8));
                    path.move_to(p(4.2, 9.8));
                    path.line_to(p(9.8, 4.2));
                }
                RecorderIcon::Undo => {
                    path.move_to(p(6.5, 2.7));
                    path.line_to(p(3.5, 5.5));
                    path.line_to(p(6.5, 8.3));
                    path.move_to(p(3.5, 5.5));
                    path.line_to(p(8., 5.5));
                    path.curve_to(p(10.5, 8.), p(10.5, 5.5));
                    path.curve_to(p(8., 10.5), p(10.5, 10.5));
                    path.line_to(p(6., 10.5));
                }
            }
            if let Ok(path) = path.build() {
                window.paint_path(path, ink);
            }
        },
    )
    .size(px(14.))
    .flex_shrink_0()
}

#[derive(Default)]
pub(super) struct Editor {
    pub filter: String,
    pub(super) line: settings_line::Line,
    pub focused: bool,
    pub(super) selected: usize,
    pub(super) from_root: bool,
    capture: Option<Capture>,
    hovered: Option<Recording>,
    menu: Option<binding_menu::Menu>,
    pub(super) reset: bool,
    alert: Option<alert::Alert>,
    pub scroll: gpui::ScrollHandle,
}
#[derive(Clone)]
struct Capture {
    id: Uuid,
    action: Recording,
    index: Option<usize>,
    baseline: Bindings,
    conflict: Option<Proposal>,
    error: Option<&'static str>,
    cancel_selected: bool,
}
#[derive(Clone)]
struct Proposal {
    edit: Edit,
    sources: Vec<Conflict>,
    keys: Vec<String>,
}

impl Capture {
    fn propose(&mut self, edit: Edit, sources: Vec<Conflict>) {
        // Only preview the destination row. The original owner keeps its key until confirmation.
        let next = self.baseline.edit_recording(self.action, edit.clone());
        let keys = self
            .action
            .keys(&next)
            .into_iter()
            .map(str::to_owned)
            .collect();
        self.conflict = Some(Proposal {
            edit,
            sources,
            keys,
        });
    }
}

impl Editor {
    pub fn cancel(&mut self) {
        self.alert = None;
        self.capture = None;
        self.from_root = false;
        self.menu = None;
        self.reset = false;
    }
    pub fn busy(&self) -> bool {
        self.capture.is_some() || self.menu_visible() || self.reset
    }
    pub fn insert(&mut self, text: &str) {
        if !self.busy() {
            self.line.commit(&mut self.filter, None, text, false);
            self.reset_selection();
        }
    }
    pub(super) fn reset_selection(&mut self) {
        self.selected = 0;
        self.scroll.set_offset(Default::default());
    }
    fn begin(&mut self, action: Recording, index: Option<usize>, baseline: Bindings) {
        self.cancel();
        self.focused = true;
        self.capture = Some(Capture {
            id: Uuid::new_v4(),
            action,
            index,
            baseline,
            conflict: None,
            cancel_selected: false,
            error: None,
        });
    }
}

impl FugueWorkspace {
    fn editor(&mut self, palette: bool) -> &mut Editor {
        if palette {
            &mut self.palette_editor
        } else {
            &mut self.settings_editor
        }
    }
    pub(super) fn begin_binding(
        &mut self,
        palette: bool,
        action: impl Into<Recording>,
        index: Option<usize>,
    ) {
        let action = action.into();
        if !palette && self.settings_sheet_visible() {
            return;
        }
        if !action.can_record(&self.prefs.shortcuts)
            || index.is_some_and(|i| i >= action.keys(&self.prefs.shortcuts).len())
        {
            self.editor(palette).cancel();
            return;
        }
        let baseline = self.prefs.shortcuts.clone();
        if palette {
            self.palette_query.blur();
        } else {
            self.search.blur();
            self.settings_editor.line.blur();
        }
        self.editor(palette).begin(action, index, baseline);
    }
    pub(super) fn finish_binding(&mut self, palette: bool) {
        let returning = palette
            && self.palette_editor.capture.is_some()
            && matches!(self.overlay, ActiveOverlay::Shortcuts);
        let restore_root = returning && self.palette_editor.from_root;
        self.editor(palette).cancel();
        if restore_root {
            self.return_to_palette();
        } else if returning {
            // The field regains its draft with a collapsed selection at the end.
            self.palette_query.focus(&self.palette_editor.filter, false);
        }
    }

    fn reset_shortcut_results(&mut self) {
        self.palette_transition.cancel_press();
        self.palette_editor.selected = 0;
        self.menu_scroll.scroll_to_item(0);
    }

    pub(super) fn commit_shortcut_query(&mut self, range: Option<Range<usize>>, text: &str) {
        if self.palette_editor.busy() {
            return;
        }
        if text.is_empty() && range.is_none() {
            self.palette_query.blur();
        } else {
            self.palette_query
                .commit(&mut self.palette_editor.filter, range, text, false);
            self.reset_shortcut_results();
        }
    }

    fn shortcut_list_key(&mut self, key: &gpui::Keystroke, chord: &str, cx: &mut Context<Self>) {
        let filter = &mut self.palette_editor.filter;
        let marked = self.palette_query.marked(filter).is_some();
        match chord {
            "escape" if marked || !filter.is_empty() => {
                filter.clear();
                self.palette_query.start_edit("");
                self.reset_shortcut_results();
            }
            "escape" | "backspace" if filter.is_empty() && !marked => self.return_to_palette(),
            "up" | "down" | "enter" if marked => {}
            "up" | "down" | "enter" => {
                let actions = self
                    .prefs
                    .shortcuts
                    .matches(filter, self.prefs.language, true);
                let selected = self.palette_editor.selected;
                if chord == "enter" {
                    if let Some(&action) = actions.get(selected) {
                        let index = (!self.prefs.shortcuts.first(action).is_empty()).then_some(0);
                        self.begin_binding(true, action, index);
                    }
                } else {
                    let i = palette_results::navigate(selected, actions.len(), chord == "down");
                    self.palette_editor.selected = i;
                    self.menu_scroll.scroll_to_item(i);
                }
            }
            _ => {
                if let Some(changed) = self.palette_query.key(filter, key, false, cx) {
                    if changed {
                        self.reset_shortcut_results();
                    }
                } else if let Some(text) = key.key_char.as_deref().filter(|_| {
                    !key.modifiers.control && !key.modifiers.alt && !key.modifiers.platform
                }) {
                    self.commit_shortcut_query(None, text);
                }
            }
        }
    }
    fn save_bindings(
        &mut self,
        next: Bindings,
        cx: &mut Context<Self>,
    ) -> Result<(), &'static str> {
        hotkey::sync(&next, cx)?;
        self.prefs.shortcuts = next;
        self.sequence = None;
        self.keymap.hint = None;
        self.prefs.save();
        Ok(())
    }
    fn edit_binding(&mut self, palette: bool, edit: Edit, confirmed: bool, cx: &mut Context<Self>) {
        let Some(capture) = self.editor(palette).capture.clone() else {
            return;
        };
        if capture.baseline != self.prefs.shortcuts {
            self.finish_binding(palette);
            return;
        }
        if !confirmed {
            let sources = capture.action.conflicts(&capture.baseline, &edit);
            if !sources.is_empty() {
                self.editor(palette)
                    .capture
                    .as_mut()
                    .unwrap()
                    .propose(edit, sources);
                if !palette {
                    self.show_shortcut_alert();
                }
                return;
            }
        }
        let next = capture.baseline.edit_recording(capture.action, edit);
        let result = if capture.action.recorded_count(&next) > binding_menu::MAX_RECORDED
            && capture.action.recorded_count(&next) > capture.action.recorded_count(&capture.baseline)
        {
            Err("You can record up to 16 shortcuts for one action.")
        } else {
            self.save_bindings(next, cx)
        };
        match result {
            Ok(()) => self.finish_binding(palette),
            Err(e) => {
                let c = self.editor(palette).capture.as_mut().unwrap();
                c.conflict = None;
                c.error = Some(e);
            }
        }
    }
    fn confirm_binding(&mut self, palette: bool, cx: &mut Context<Self>) {
        if let Some(edit) = self
            .editor(palette)
            .capture
            .as_ref()
            .and_then(|c| c.conflict.as_ref().map(|p| p.edit.clone()))
        {
            self.edit_binding(palette, edit, true, cx);
        }
    }
    pub(super) fn shortcut_key(
        &mut self,
        ev: &KeyDownEvent,
        palette: bool,
        cx: &mut Context<Self>,
    ) {
        let key = &ev.keystroke;
        let chord = stroke(key);
        cx.stop_propagation();
        cx.notify();
        if let Some(capture) = self.editor(palette).capture.clone() {
            if ev.is_held {
                return;
            }
            if chord == "escape" || self.prefs.shortcuts != capture.baseline {
                self.finish_binding(palette);
                return;
            }
            if capture.conflict.is_some() {
                if chord == "enter" {
                    self.confirm_binding(palette, cx);
                }
                return;
            }
            if palette && matches!(chord.as_str(), "up" | "down") {
                if capture.action.custom(&capture.baseline) {
                    self.palette_editor
                        .capture
                        .as_mut()
                        .unwrap()
                        .cancel_selected = !capture.cancel_selected;
                }
                return;
            }
            if palette && chord == "enter" {
                if !capture.cancel_selected && capture.action.custom(&capture.baseline) {
                    self.edit_binding(true, Edit::Reset, false, cx);
                } else {
                    self.finish_binding(true);
                }
                return;
            }
            // Removing a binding is an explicit action on the Settings
            // recorder. Bare Delete and Backspace leave recording active.
            if key.key.is_empty()
                || matches!(
                    key.key.as_str(),
                    "shift" | "control" | "alt" | "win" | "ctrl"
                )
            {
                return;
            }
            if !(key.modifiers.control || key.modifiers.alt || key.modifiers.platform) {
                self.editor(palette).capture.as_mut().unwrap().error =
                    Some("Use Ctrl, Alt or Win with a key.");
                return;
            }
            if matches!(
                chord.as_str(),
                "alt-f4" | "alt-tab" | "ctrl-alt-delete" | "win-l"
            ) {
                self.editor(palette).capture.as_mut().unwrap().error =
                    Some("This shortcut is reserved by Windows.");
                return;
            }
            self.edit_binding(palette, Edit::Bind(capture.index, chord), false, cx);
            return;
        }
        if !palette && self.settings_editor.menu_visible() {
            self.binding_menu_key(ev, cx);
            return;
        }
        if self.editor(palette).busy() {
            self.finish_binding(palette);
            return;
        }
        if palette {
            self.shortcut_list_key(key, &chord, cx);
            return;
        }
        let filter = self.settings_editor.filter.clone();
        let actions = self
            .prefs
            .shortcuts
            .settings_actions(&filter, self.prefs.language);
        let editor = self.editor(palette);
        match chord.as_str() {
            "escape" if filter.is_empty() => editor.focused = false,
            "escape" => {
                editor.filter.clear();
                editor.line.focus("", false);
                editor.reset_selection();
            }
            "up" | "down" => {
                editor.selected = if chord == "up" {
                    editor.selected.saturating_sub(1)
                } else {
                    (editor.selected + 1).min(actions.len().saturating_sub(1))
                };
                editor.scroll.scroll_to_item(editor.selected);
            }
            "enter" => {
                if let Some(&action) = actions.get(editor.selected) {
                    let index = (!action.keys(&self.prefs.shortcuts).is_empty()).then_some(0);
                    self.begin_binding(palette, action, index);
                }
            }
            "backspace" => {
                editor.line.delete(&mut editor.filter, true, false, false);
                editor.reset_selection();
            }
            "ctrl-v" => {
                if let Some(text) = cx.read_from_clipboard().and_then(|i| i.text()) {
                    editor.insert(&text);
                }
            }
            _ if !key.modifiers.control && !key.modifiers.alt && !key.modifiers.platform => {
                if let Some(text) = &key.key_char {
                    editor.insert(text);
                }
            }
            _ => {}
        }
    }

    fn capture_message(
        &self,
        c: &Capture,
        palette: bool,
        live: bool,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        let t = if palette { self.palette_colors() } else { self.theme() };
        let title = c.action.title(&c.baseline, self.prefs.language);
        let mut body = div()
            .p(px(12.))
            .flex()
            .flex_col()
            .gap(px(10.))
            .text_size(px(13.))
            .text_color(t.foreground);
        if let Some(proposal) = &c.conflict {
            let (sources, question, _) = proposal.description(c, self.prefs.language);
            body = body.child(
                div().id("palette-conflicts").max_h(px(124.)).overflow_y_scroll()
                    .child(sources)
            ).child(question).child(
                div()
                    .flex()
                    .justify_end()
                    .gap(px(8.))
                    .child(
                        div()
                            .id("cancel-transfer")
                            .rounded(px(6.))
                            .px(px(12.))
                            .py(px(5.))
                            .bg(t.capsule_fill())
                            .child(self.tr("Cancel"))
                            .when(live, |d| {
                                d.cursor_pointer()
                                    .on_click(cx.listener(move |this, _, _, cx| {
                                        this.finish_binding(palette);
                                        cx.notify();
                                    }))
                            }),
                    )
                    .child(
                        div()
                            .id("confirm-transfer")
                            .rounded(px(6.))
                            .px(px(12.))
                            .py(px(5.))
                            .bg(t.accent_solid)
                            .text_color(t.accent_on_solid)
                            .child(self.tr("Replace"))
                            .when(live, |d| {
                                d.cursor_pointer()
                                    .on_click(cx.listener(move |this, _, _, cx| {
                                        this.confirm_binding(palette, cx);
                                        cx.notify();
                                    }))
                            }),
                    ),
            );
        } else {
            let prompt = if self.prefs.language.is_chinese() {
                format!("请为“{title}”按下快捷键…")
            } else {
                format!("Press shortcut for “{title}”…")
            };
            body = body
                .child(
                    div()
                        .h(px(30.))
                        .rounded(px(9.))
                        .bg(t.palette_input())
                        .flex()
                        .items_center()
                        .gap(px(7.))
                        .px(px(8.))
                        .child(div().id("cancel-record").child("‹").on_click(cx.listener(
                            move |this, _, _, cx| {
                                this.finish_binding(palette);
                                cx.notify();
                            },
                        )))
                        .child(div().flex_1().truncate().child(prompt)),
                )
                .child(
                    div()
                        .text_size(px(12.))
                        .text_color(if c.error.is_some() {
                            rgb(0xd86838).into()
                        } else {
                            t.secondary
                        })
                        .child(
                            self.tr(c
                                .error
                                .unwrap_or("Press any shortcut key combination, or Esc to cancel")),
                        ),
                );
        }
        body.into_any_element()
    }

    pub(super) fn shortcut_content(&self) -> Content {
        let editor = &self.palette_editor;
        let rows = if editor.capture.is_none() {
            self.prefs
                .shortcuts
                .matches(&editor.filter, self.prefs.language, true)
                .into_iter()
                .map(|action| {
                    let key = self.prefs.shortcuts.first(action);
                    (action, (!key.is_empty()).then(|| label(key)))
                })
                .collect()
        } else {
            vec![]
        };
        Content {
            rows,
            selected: editor.selected,
            query: editor.filter.clone(),
            capture: editor.capture.clone(),
            direct: editor.from_root,
        }
    }

    fn shortcut_list(
        &self,
        page: &Content,
        scale: f32,
        live: bool,
        height: f32,
        cx: &mut Context<Self>,
    ) -> impl IntoElement {
        let t = self.palette_colors();
        let mut section = "";
        div()
            .id("shortcut-results")
            .max_h(px((height - 175.).clamp(100., 426.) * scale))
            .py(px(4. * scale))
            .flex()
            .flex_col()
            .gap(px(2. * scale))
            .map(|d| self.palette_transition.list(d, live, scale))
            .when(page.rows.is_empty(), |d| {
                d.child(
                    div()
                        .h(px(56. * scale))
                        .flex()
                        .items_center()
                        .justify_center()
                        .text_color(t.secondary)
                        .child(self.tr("No matching options")),
                )
            })
            .children(page.rows.iter().enumerate().map(|(i, (action, key))| {
                let action = *action;
                let head = section != action.section;
                section = action.section;
                let selected = page.selected == i;
                let ink = if selected {
                    t.accent_on_solid
                } else {
                    t.foreground
                };
                let detail = if selected {
                    ink.opacity(0.85)
                } else {
                    t.tertiary
                };
                let index = key.is_some().then_some(0);
                let key = key.clone();
                div()
                    .flex()
                    .flex_col()
                    .flex_shrink_0()
                    .w_full()
                    .when(head, |d| {
                        d.child(
                            div()
                                .h(px((if i == 0 { 16. } else { 26. }) * scale))
                                .pt(px((if i == 0 { 0. } else { 9. }) * scale))
                                .pl(px(12. * scale))
                                .text_size(px(11. * scale))
                                .line_height(px((if i == 0 { 12. } else { 14. }) * scale))
                                .font_weight(FontWeight::SEMIBOLD)
                                .text_color(t.tertiary)
                                .child(div().relative()
                                    .top(px(palette_results::heading_offset(self.tr(action.section).is_ascii()) * scale))
                                    .child(self.tr(action.section))),
                        )
                    })
                    .child(self.palette_item(page.rows.len(), i, 28. * scale, cx, move |v, cx| {
                        div()
                            .id(action.id)
                            .w_full()
                            .h(px(28. * scale))
                            .flex()
                            .items_center()
                            .px(px(10. * scale))
                            .gap(px(8. * scale))
                            .rounded(px(8. * scale))
                            .text_color(ink)
                            .when(selected, |d| d.bg(t.accent_solid))
                            .child(
                                div()
                                    .flex_1()
                                    .min_w_0()
                                    .truncate()
                                    .child(v.tr(action.title)),
                            )
                            .child(
                                div()
                                    .flex_shrink_0()
                                    .text_size(px(12. * scale))
                                    .text_color(detail)
                                    .child(
                                        key.unwrap_or_else(|| v.tr("None").to_owned()),
                                    ),
                            )
                            .child(palette_results::more(if selected { ink } else { t.secondary }, scale))
                            .when(live, |d| {
                                v.palette_button(d, i, cx, move |v, _, _| {
                                    if matches!(v.overlay, ActiveOverlay::Shortcuts)
                                        && !v.palette_editor.busy()
                                    {
                                        v.palette_editor.selected = i;
                                        v.begin_binding(true, action, index);
                                    }
                                })
                            })
                            .into_any_element()
                    }))
            }))
    }

    fn recording_rows(&self, c: &Capture, live: bool, scale: f32, cx: &mut Context<Self>) -> impl IntoElement {
        let t = self.palette_colors();
        let title = c.action.title(&c.baseline, self.prefs.language);
        let custom = c.action.custom(&c.baseline);
        let hint = if let Some(error) = c.error {
            self.tr(error).to_string()
        } else if self.prefs.language.is_chinese() {
            format!("为“{title}”输入新的快捷键，按 Esc 取消。")
        } else {
            format!("Type a new keybinding for “{title}” — press Esc to cancel.")
        };
        div()
            .flex()
            .flex_col()
            .child(
                div()
                    .px(px(13. * scale))
                    .pb(px(12. * scale))
                    .flex()
                    .gap(px(8. * scale))
                    .items_center()
                    .text_color(if c.error.is_some() {
                        rgb(0xd86838).into()
                    } else {
                        t.secondary
                    })
                    .child(div().flex_shrink_0().text_size(px(15. * scale)).child("⌨"))
                    .child(
                        div()
                            .flex_1()
                            .min_w_0()
                            .whitespace_normal()
                            .text_size(px(12. * scale))
                            .line_height(px(16. * scale))
                            .child(hint),
                    ),
            )
            .child(
                div().py(px(4. * scale)).flex().flex_col().gap(px(2. * scale)).children(
                    [true, false]
                        .into_iter()
                        .filter(|reset| !*reset || custom)
                        .map(|reset| {
                            let selected = if reset {
                                !c.cancel_selected
                            } else {
                                !custom || c.cancel_selected
                            };
                            let ink = if selected {
                                t.accent_on_solid
                            } else {
                                t.foreground
                            };
                            div()
                                .id(if reset { "reset-key" } else { "cancel-key" })
                                .rounded(px(8. * scale))
                                .h(px(28. * scale))
                                .flex()
                                .items_center()
                                .gap(px(8. * scale))
                                .px(px(10. * scale))
                                .text_color(ink)
                                .when(selected, |d| d.bg(t.accent_solid))
                                .child(div().flex_1().min_w_0().truncate().child(self.tr(
                                    if reset {
                                        "Reset to Default Shortcut"
                                    } else {
                                        "Cancel Shortcut Recording"
                                    },
                                )))
                                .child(
                                    div()
                                        .text_size(px(12. * scale))
                                        .text_color(if selected {
                                            ink.opacity(0.85)
                                        } else {
                                            t.tertiary
                                        })
                                        .child(if reset { "↩" } else { "Esc" }),
                                )
                                .child(palette_results::more(if selected { ink } else { t.secondary }, scale))
                                .when(live, |d| {
                                    d.cursor_pointer()
                                        .on_mouse_move(cx.listener(
                                            move |v, e: &MouseMoveEvent, _, cx| {
                                                if v.palette_mouse == Some(e.position)
                                                    || e.pressed_button.is_some()
                                                {
                                                    return;
                                                }
                                                v.palette_mouse = Some(e.position);
                                                if let Some(c) = v.palette_editor.capture.as_mut() {
                                                    if c.cancel_selected == reset {
                                                        c.cancel_selected = !reset;
                                                        cx.notify();
                                                    }
                                                }
                                            },
                                        ))
                                        .on_click(cx.listener(move |v, _, _, cx| {
                                            if reset {
                                                v.edit_binding(true, Edit::Reset, false, cx);
                                            } else {
                                                v.finish_binding(true);
                                            }
                                            cx.notify();
                                        }))
                                })
                        }),
                ),
            )
    }

    pub(super) fn shortcut_palette(
        &self,
        page: &Content,
        alpha: f32,
        live: bool,
        height: f32,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        let scale = 0.98 + 0.02 * alpha;
        let chip = if page.direct {
            ""
        } else {
            self.tr("Change Shortcut")
        };
        let mut panel = self.palette_panel(scale)
            .text_size(px(palette_results::label_size(self.prefs.language.is_chinese()) * scale))
            .when(live, |d| {
                Self::track_query_drag(Self::transient_panel(d, cx), cx)
            });
        if let Some(capture) = &page.capture {
            if capture.conflict.is_some() {
                panel = panel.child(self.capture_message(capture, true, live, cx));
            } else {
                let title = capture.action.title(&capture.baseline, self.prefs.language);
                let prompt = if self.prefs.language.is_chinese() {
                    format!("请为“{title}”按下快捷键…")
                } else {
                    format!("Press shortcut for “{title}”…")
                };
                panel = panel
                    .child(
                        self.subpage_field(chip, "", &prompt, scale, false, cx)
                            .mx(px(6. * scale))
                            .mt(px(6. * scale))
                            .mb(px(4. * scale)),
                    )
                    .child(
                        div()
                            .px(px(6. * scale))
                            .child(self.recording_rows(capture, live, scale, cx)),
                    )
                    .when(page.direct, |d| d.child(self.command_footer(scale)));
            }
        } else {
            panel = panel
                .child(
                    self.subpage_field(
                        chip,
                        &page.query,
                        self.tr("Search actions…"),
                        scale,
                        live,
                        cx,
                    )
                    .mx(px(6. * scale))
                    .mt(px(6. * scale))
                    .mb(px(4. * scale)),
                )
                .child(
                    div()
                        .px(px(6. * scale))
                        .flex()
                        .flex_col()
                        .min_h_0()
                        .child(self.shortcut_list(page, scale, live, height, cx)),
                );
        }
        div()
            .absolute()
            .inset_0()
            .opacity(alpha)
            .flex()
            .items_start()
            .justify_center()
            .pt(px(92. * scale))
            .when(live, |d| Self::track_query_drag(d, cx))
            .child(panel)
            .into_any_element()
    }
}

#[derive(Clone)]
pub(super) struct Content {
    rows: Vec<(Action, Option<String>)>,
    query: String,
    pub(super) selected: usize,
    capture: Option<Capture>,
    direct: bool,
}

impl Content {
    pub(super) fn same_button(&self, next: &Self, index: usize) -> bool {
        self.capture.is_none() && next.capture.is_none() && self.query == next.query
            && self.rows.get(index).zip(next.rows.get(index)).is_some_and(|(a, b)| a == b)
    }
}

impl FugueWorkspace {
    fn recorder_control(
        &self,
        capture: &Capture,
        clear: bool,
        cx: &Context<Self>,
    ) -> gpui::Stateful<gpui::Div> {
        let id = capture.id;
        let remove = capture.index.filter(|_| clear);
        self.switches.pressed.shaped_card(
            format!("recorder-{id}-{clear}").into(),
            0.6,
            settings_switch::ButtonShape::Capsule,
            cx.listener(move |v, _, _, cx| {
                if v.settings_page != SettingsTab::Shortcuts || v.settings_sheet_visible()
                    || !v.settings_editor.capture.as_ref().is_some_and(|c| c.id == id)
                {
                    return;
                }
                if let Some(index) = remove {
                    v.edit_binding(false, Edit::Remove(index), false, cx);
                } else {
                    v.settings_editor.cancel();
                }
                cx.notify();
            }),
        ).size(px(14.))
    }

    fn settings_binding_row(
        &self,
        action: Recording,
        i: usize,
        divider: bool,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        let b = &self.prefs.shortcuts;
        let t = self.theme();
        let editor = &self.settings_editor;
        let capture = editor.capture.as_ref().filter(|c| c.action == action);
        let keys = capture
            .and_then(|c| c.conflict.as_ref())
            .map(|p| p.keys.iter().map(String::as_str).collect())
            .unwrap_or_else(|| action.keys(b));
        let empty = keys.is_empty();
        let add = !empty && binding_menu::can_add(action, b);
        let mut indices = (0..keys.len()).map(Some).collect::<Vec<_>>();
        if empty || capture.is_some_and(|c| c.index.is_none() && c.conflict.is_none()) {
            indices.push(None);
        }
        let mut buttons = div().flex_none().w(px(160.)).flex().flex_col().gap(px(4.));
        for index in indices {
            let recording = capture.filter(|c| c.index == index && c.conflict.is_none());
            if let Some(c) = recording {
                let mut row = div()
                    .relative()
                    .h(px(24.))
                    .px(px(6.))
                    .flex()
                    .gap(px(3.))
                    .items_center()
                    .bg(if t.dark { t.surface } else { gpui::white() })
                    .rounded(px(5.))
                    .child(
                        div()
                            .absolute()
                            .inset(px(-2.))
                            .rounded(px(7.))
                            .border(px(3.))
                            .border_color(t.accent_alpha(0.65)),
                    )
                    .child(
                        div()
                            .flex_1()
                            .truncate()
                            .text_color(t.secondary)
                            .text_size(px(12.))
                            .child(self.tr("Type Shortcut…")),
                    );
                if index.is_some() {
                    let cancel = self.tr("Cancel Recording");
                    row = row.child(
                        self.recorder_control(c, false, cx)
                            .bg(gpui::rgb(0xff9500))
                            .child(recorder_icon(RecorderIcon::Undo, gpui::white()))
                            .tooltip(move |_, cx| update_notice::detail(cancel, t, cx)),
                    );
                }
                let stop = if let Some(j) = index {
                    let name = action.title(b, self.prefs.language);
                    let key = label(keys[j]);
                    if self.prefs.language.is_chinese() {
                        format!("从“{name}”移除 {key}")
                    } else {
                        format!("Remove {key} from {name}")
                    }
                } else {
                    self.tr("Stop Recording").to_owned()
                };
                row = row.child(
                    self.recorder_control(c, true, cx)
                        .tooltip(move |_, cx| update_notice::detail(stop.clone(), t, cx))
                        .bg(t.secondary)
                        .child(recorder_icon(RecorderIcon::Clear, t.surface)),
                );
                buttons = buttons.child(row);
                if let Some(message) = c.error {
                    buttons = buttons.child(
                        div()
                            .text_color(t.secondary)
                            .text_size(px(10.))
                            .child(self.tr(message)),
                    );
                }
            } else {
                let text = index
                    .map(|j| label(keys[j]))
                    .unwrap_or_else(|| self.tr("Record Shortcut").to_string());
                let tip = self.tr(if empty {
                    "Click to record a shortcut."
                } else {
                    "Click to record a different shortcut."
                });
                buttons = buttons.child(
                    div()
                        .id(SharedString::from(format!(
                            "record-{}-{index:?}",
                            action.id(b)
                        )))
                        .h(px(24.))
                        .w_full()
                        .flex()
                        .items_center()
                        .justify_center()
                        .rounded(px(5.))
                        .bg(t.fg_alpha(if empty { 0.055 } else { 0.10 }))
                        .text_size(px(if empty { 12. } else { 13. }))
                        .text_color(if !empty { t.foreground } else if t.dark {
                            t.secondary
                        } else {
                            t.secondary.opacity(0.78)
                        })
                        .when(!empty, |d| d.font_weight(FontWeight::MEDIUM))
                        .when(!action.can_record(b), |d| d.opacity(0.5))
                        .child(div().truncate().child(text))
                        .tooltip(move |_, cx| update_notice::detail(tip, t, cx))
                        .when(action.can_record(b), |d| {
                            d.active(|s| s.opacity(0.6)).on_click(cx.listener(move |v, _, _, cx| {
                                v.begin_binding(false, action, index);
                                cx.notify();
                            }))
                            .on_mouse_down(
                                MouseButton::Right,
                                cx.listener(move |v, e: &MouseDownEvent, w, cx| {
                                    v.open_shortcut_menu(Some((action, index)), e, w, cx);
                                }),
                            )
                        }),
                );
            }
        }
        let title = action.title(b, self.prefs.language);
        let show_add = !empty && (capture.is_some_and(|c| c.conflict.is_none()) || editor.hovered == Some(action));
        let add_tip = format!("{}{title}", self.tr("Add a shortcut for "));
        let mut root = div()
            .id(("binding-row", i))
            .py(px(7.))
            .flex()
            .flex_col()
            .gap(px(4.))
            .when(divider, |d| d.border_b_1().border_color(t.fg_alpha(0.09)))
            .on_hover(cx.listener(move |v, on, _, cx| {
                let e = &mut v.settings_editor;
                if *on {
                    e.hovered = Some(action);
                } else if e.hovered == Some(action) {
                    e.hovered = None;
                }
                cx.notify();
            }))
            .when(action.can_record(b), |d| {
                d.on_mouse_down(
                    MouseButton::Right,
                    cx.listener(move |v, e: &MouseDownEvent, w, cx| {
                        v.open_shortcut_menu(Some((action, (!empty).then_some(0))), e, w, cx);
                    }),
                )
            })
            .child(
                div()
                    .flex()
                    .items_start()
                    .gap(px(8.))
                    .child(
                        div()
                            .flex_1()
                            .min_w_0()
                            .truncate()
                            .line_height(px(24.))
                            .when(!self.prefs.language.is_chinese(), |d| {
                                d.font_weight(FontWeight::SEMIBOLD).text_color(t.fg_alpha(0.91))
                            })
                            .child(title),
                    )
                    .child(
                        div()
                            .w(px(16.))
                            .h(px(24.))
                            .flex()
                            .items_center()
                            .justify_center()
                            .when(show_add, |d| {
                                d.child(
                                    div()
                                        .id(("add-binding", i))
                                        .tooltip(move |_, cx| update_notice::detail(add_tip.clone(), t, cx))
                                        .rounded_full()
                                        .bg(t.secondary)
                                        .size(px(14.))
                                        .child(recorder_icon(RecorderIcon::Add, t.surface))
                                        .when(!add, |d| d.opacity(0.45))
                                        .when(add, |d| d.active(|s| s.opacity(0.6))
                                            .on_click(cx.listener(move |v, _, _, cx| {
                                                if binding_menu::can_add(action, &v.prefs.shortcuts) {
                                                    v.begin_binding(false, action, None);
                                                    cx.notify();
                                                }
                                            }))),
                                )
                            }),
                    )
                    .child(buttons),
            );
        if let Some(c) = action.configured(b) {
            if let Some(warning) = c.argument_warning(&b.file.0.as_ref().unwrap().doc) {
                root = root.child(
                    div()
                        .text_size(px(10.5))
                        .text_color(gpui::rgb(if t.dark { 0xffaa40 } else { 0xb5600a }))
                        .child(warning),
                );
            }
        }
        root.into_any_element()
    }

    fn catalog_row(
        &self,
        row: crate::shortcuts::SettingsRow,
        i: usize,
        divider: bool,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        use crate::shortcuts::SettingsRow;
        let t = self.theme();
        let line = div().when(divider, |d| d.border_b_1().border_color(t.fg_alpha(0.09)));
        let (keys, argument) = match row {
            SettingsRow::Heading {
                title, show_info, ..
            } => {
                return line
                    .h(px(40.))
                    .flex()
                    .items_center()
                    .justify_between()
                    .child(self.tr(title))
                    .when(show_info, |d| {
                        let help =
                            self.tr("Bindable only with arguments, from your configuration file");
                        d.child(
                            div()
                                .id(("argument-help", i))
                                .text_color(t.secondary)
                                .size(px(16.))
                                .flex()
                                .items_center()
                                .justify_center()
                                .rounded_full()
                                .border_1()
                                .border_color(t.secondary)
                                .text_size(px(11.))
                                .child("i")
                                .tooltip(move |_, cx| update_notice::detail(help, t, cx)),
                        )
                    })
                    .into_any_element()
            }
            SettingsRow::Binding(r) => {
                let Some(index) = r.tab_index() else {
                    return self.settings_binding_row(r, i, divider, cx);
                };
                let keys = r
                    .keys(&self.prefs.shortcuts)
                    .into_iter()
                    .map(label)
                    .collect::<Vec<_>>()
                    .join("  ");
                (keys, format!("index: {index}"))
            }
            SettingsRow::SendKey { chord, key } => (label(chord), format!("key: {key}")),
        };
        line.pl(px(14.))
            .h(px(34.))
            .flex()
            .items_center()
            .gap(px(8.))
            .text_size(px(12.))
            .child(
                div()
                    .min_w(px(56.))
                    .px(px(8.))
                    .h(px(22.))
                    .rounded(px(5.))
                    .bg(t.fg_alpha(0.10))
                    .flex()
                    .items_center()
                    .justify_center()
                    .font_weight(FontWeight::MEDIUM)
                    .child(keys),
            )
            .child(
                div()
                    .font_family("Consolas")
                    .text_color(t.secondary)
                    .child(argument),
            )
            .into_any_element()
    }

    pub(super) fn shortcut_settings(&self, cx: &mut Context<Self>) -> gpui::AnyElement {
        let t = self.theme();
        let editor = &self.settings_editor;
        let actions = self
            .prefs
            .shortcuts
            .settings_rows(&editor.filter, self.prefs.language);
        let details = self.keymap_details();
        let modes = self.mode_sections();
        let empty = actions.is_empty() && details.is_none() && modes.is_empty();
        // Match the two-line macOS caption without changing CJK font metrics.
        let latin = !self.prefs.language.is_chinese();
        let hint = if latin && !t.dark { t.tertiary.opacity(0.80) } else { t.tertiary };
        let mut root=div().text_size(px(13.)).pt(px(12.))
            .when(!self.prefs.language.is_chinese(), |d| d.font_family("Segoe UI Variable Small"))
            .child(div().id("key-filter").h(px(28.)).px(px(9.)).rounded_full().border_1()
                .border_color(if editor.focused && !editor.busy() && editor.alert.is_none(){t.accent_solid}else{t.fg_alpha(0.14)}).bg(t.surface).flex().items_center().gap(px(5.))
                .child(symbol("⌕",t.tertiary))
                .child(editor.line.field(&editor.filter,self.tr("Filter Shortcuts…"),editor.focused && !editor.busy(),false,false,13.,t))
                .when(!editor.filter.is_empty(),|d|d.child(div().id("clear-key-filter")
                    .size(px(14.)).cursor_pointer().rounded_full().bg(t.secondary).child(recorder_icon(RecorderIcon::Clear, t.surface))
                    .on_mouse_down(MouseButton::Left,|_,_,cx|cx.stop_propagation())
                    .on_click(cx.listener(|this,_,_,cx|{
                        this.search.blur();
                        let editor=&mut this.settings_editor;
                        editor.cancel();
                        editor.focused=true;
                        editor.line.focus(&editor.filter,true);
                        editor.line.commit(&mut editor.filter,None,"",false);
                        editor.reset_selection();
                        cx.notify();
                    }))))
                .on_mouse_down(MouseButton::Left,cx.listener(|this,e:&MouseDownEvent,_,cx|{
                    this.search.blur();
                    let editor=&mut this.settings_editor;
                    editor.cancel();
                    editor.focused=true;
                    editor.line.down(&editor.filter,e);
                    cx.notify();
                })))
            .child(div().mt(px(16.)).mx(px(10.)).text_size(px(if latin { 10.6 } else { 10.5 }))
                .line_height(px(13.)).text_color(hint)
                .child(self.tr("A shortcut recorded here takes priority over file-based configuration. Search for a key, such as cmd+k, to see everything bound to it. The first result is the one the key performs.").replace("cmd+k", "Ctrl+K")))
            .children(details)
            .when(empty,|d|d.child(div().p(px(18.)).text_color(t.secondary).child(self.tr("No matching shortcuts"))));
        let mut start = 0;
        while start < actions.len() {
            let section = actions[start].section();
            let mut end = start + 1;
            while end < actions.len() && actions[end].section() == section {
                end += 1;
            }
            root = root
                .child(
                    self.settings_group_title(section)
                        .pl(px(10.))
                        .mt(px(28.))
                        .h(px(20.))
                        .line_height(px(20.)),
                )
                .child(
                    div()
                        .mt(px(8.))
                        .bg(t.settings_group_fill())
                        .px(px(10.))
                        .rounded(px(12.))
                        .children(
                            (start..end).map(|i| self.catalog_row(actions[i], i, i + 1 < end, cx)),
                        ),
                );
            if section == "Global" {
                root = root.child(
                    div()
                        .mt(px(8.))
                        .min_h(px(13.))
                        .line_height(px(13.))
                        .mx(px(10.))
                        .text_size(px(10.5))
                        .text_color(hint)
                        .child(self.tr(
                            "Works from any app: shows Fugue, or hides it when it's in front.",
                        )),
                );
            }
            start = end;
        }
        root.children(modes).into_any_element()
    }

    fn mode_sections(&self) -> Vec<gpui::AnyElement> {
        let mut sections = Vec::new();
        let Some(program) = &self.prefs.shortcuts.file.0 else {
            return sections;
        };
        let doc = &program.doc;
        let t = self.theme();
        let lang = self.prefs.language;
        let query = crate::shortcuts::file::Search::new(&self.settings_editor.filter);
        for mode in &doc.modes {
            if !query.scope(Some(&mode.name)) {
                continue;
            }
            let all = query.whole_mode(&mode.name);
            let rows = doc
                .bindings
                .iter()
                .rev()
                .filter(|r| {
                    if r.mode.as_ref() != Some(&mode.name) {
                        return false;
                    }
                    let title = r.title(doc);
                    let target = r.action.as_deref().unwrap_or_default();
                    let def = doc.actions.iter().find(|d| d.name == target);
                    all || query.keys(&r.key)
                        || query.text(&format!(
                            "{title} {} {target} {} {}",
                            lang.text(title),
                            def.and_then(|d| d.description.as_deref())
                                .unwrap_or_default(),
                            def.and_then(|d| d.keywords.as_deref()).unwrap_or_default()
                        ))
                })
                .collect::<Vec<_>>();
            let blocked = doc
                .removals
                .iter()
                .filter(|r| {
                    r.mode.as_ref() == Some(&mode.name)
                        && r.action.is_none()
                        && !r.key.is_empty()
                        && (all || query.keys(&r.key))
                })
                .map(|r| label(&r.key))
                .collect::<Vec<_>>();
            if !all && rows.is_empty() && blocked.is_empty() {
                continue;
            }
            let detail = if mode.exclusive {
                "Exclusive. Keys this mode doesn’t bind are ignored while it’s active."
            } else {
                "Keys this mode doesn’t bind do what they do outside it."
            };
            let mut section = div()
                .mt(px(26.))
                .flex()
                .flex_col()
                .gap(px(8.))
                .text_color(t.foreground)
                .child(
                    div()
                        .mx(px(10.))
                        .font_weight(FontWeight::SEMIBOLD)
                        .child(mode.name.clone()),
                )
                .child(
                    div()
                        .mx(px(10.))
                        .text_color(t.secondary)
                        .text_size(px(11.))
                        .child(self.tr(detail)),
                );
            if !rows.is_empty() {
                let mut card = div().rounded(px(12.)).bg(t.settings_group_fill()).px(px(10.));
                for (i, r) in rows.into_iter().enumerate() {
                    let source = r.source.rsplit(['/', '\\']).next().unwrap_or_default();
                    card = card.child(
                        div()
                            .flex()
                            .items_start()
                            .gap(px(8.))
                            .py(px(8.))
                            .when(i > 0, |d| d.border_t_1().border_color(t.fg_alpha(0.10)))
                            .child(
                                div()
                                    .flex_1()
                                    .min_w_0()
                                    .child(
                                        div().truncate().child(lang.text(r.title(doc)).to_owned()),
                                    )
                                    .child(
                                        div()
                                            .mt(px(3.))
                                            .truncate()
                                            .text_size(px(10.))
                                            .text_color(t.secondary)
                                            .child(source.to_owned()),
                                    ),
                            )
                            .child(
                                div()
                                    .rounded(px(5.))
                                    .bg(t.fg_alpha(0.10))
                                    .px(px(8.))
                                    .min_h(px(24.))
                                    .max_w(px(210.))
                                    .flex()
                                    .items_center()
                                    .text_size(px(12.))
                                    .font_weight(FontWeight::MEDIUM)
                                    .child(div().truncate().child(label(&r.key))),
                            ),
                    );
                }
                section = section.child(card);
            }
            if !blocked.is_empty() {
                section=section.child(div().mx(px(10.)).text_size(px(11.)).text_color(t.secondary)
                    .child(self.tr("These keys do nothing while the mode is active. Your configuration file blocks them.")))
                    .child(div().mx(px(10.)).text_size(px(12.)).font_weight(FontWeight::MEDIUM).child(blocked.join(", ")));
            }
            sections.push(section.into_any_element());
        }
        sections
    }
    fn keymap_details(&self) -> Option<gpui::AnyElement> {
        let t = self.theme();
        let search = crate::shortcuts::file::Search::new(&self.settings_editor.filter);
        let mut root = div().mt(px(12.)).text_size(px(12.)).text_color(t.secondary);
        let mut visible = false;
        if !self.keymap.modes.is_empty() {
            visible = true;
            let names = self
                .keymap
                .modes
                .iter()
                .map(|m| m.name.as_str())
                .collect::<Vec<_>>()
                .join(" → ");
            root = root.child(
                div()
                    .mx(px(10.))
                    .child(format!("{}  {names}", self.tr("Mode"))),
            );
        }
        if self.keymap.loading {
            visible = true;
            root = root.child(self.tr("Loading configuration…"));
        }
        if let Some(error) = &self.keymap.error {
            visible = true;
            root = root.child(
                div()
                    .p(px(8.))
                    .text_color(gpui::rgb(0xe65448))
                    .child(error.chars().take(300).collect::<String>()),
            );
        }
        if let Some(p) = &self.prefs.shortcuts.file.0 {
            let mut header = false;
            for (r, removed) in p
                .doc
                .bindings
                .iter()
                .map(|r| (r, false))
                .chain(p.doc.removals.iter().map(|r| (r, true)))
            {
                if !search.scope(None)
                    || r.key.is_empty()
                    || r.mode.is_some()
                    || (!removed && p.managed(r))
                {
                    continue;
                }
                let key = label(&r.key);
                let name = if removed {
                    self.tr("Unbound")
                } else {
                    self.prefs.language.text(r.title(&p.doc))
                };
                let source = r.source.rsplit(['/', '\\']).next().unwrap_or_default();
                if !search.keys(&r.key)
                    && !search.text(&format!(
                        "{name} {source} {}",
                        r.action.as_deref().unwrap_or_default()
                    ))
                {
                    continue;
                }
                if !header {
                    header = true;
                    root = root.child(
                        div()
                            .px(px(9.))
                            .py(px(5.))
                            .child(self.tr("Configuration File")),
                    );
                }
                visible = true;
                root = root.child(
                    div()
                        .flex()
                        .items_center()
                        .gap(px(9.))
                        .px(px(9.))
                        .py(px(5.))
                        .border_b_1()
                        .border_color(t.fg_alpha(0.07))
                        .child(div().text_color(t.foreground).child(name.to_owned()))
                        .child(div().flex_1().truncate().child(source.to_owned()))
                        .child(div().max_w(px(210.)).truncate().child(key)),
                );
            }
        }
        visible.then(|| root.into_any_element())
    }

    pub(super) fn shortcut_options(&self, cx: &mut Context<Self>) -> gpui::AnyElement {
        let t = self.theme();
        div()
            .flex_1()
            .flex()
            .justify_end()
            .pr(px(8.))
            .child(
                div()
                    .id("key-settings-options")
                    .occlude()
                    .size(px(36.))
                    .rounded_full()
                    .bg(t.surface.blend(hsla(0., 0., 1., if t.dark { 0.045 } else { 0.52 })))
                    .shadow(vec![gpui::BoxShadow {
                        color: hsla(0., 0., 0., if t.dark { 0.10 } else { 0.19 }),
                        offset: gpui::point(px(0.), px(7.)),
                        blur_radius: px(20.),
                        spread_radius: px(0.),
                    }])
                    .hover(|d| d.bg(t.surface.blend(t.fg_alpha(0.04))))
                    .when(self.settings_editor.configuration_open(), |d| {
                        d.bg(t.surface.blend(t.fg_alpha(0.10)))
                    })
                    .flex()
                    .items_center()
                    .justify_center()
                    .child(
                        div().size(px(14.)).rounded_full().bg(t.fg_alpha(0.035))
                            .flex().items_center().justify_center().gap(px(2.5))
                            .children((0..3).map(|_| div().size(px(2.5)).rounded_full().bg(t.foreground))),
                    )
                    .when(!self.settings_editor.busy(), |d| {
                        let tip = self.tr("Copy the configuration path, export recorded shortcuts as Lua, or reset them");
                        d.tooltip(move |_, cx| update_notice::detail(tip, t, cx))
                    })
                    .on_mouse_down(MouseButton::Left, cx.listener(|this, e, w, cx| {
                        this.open_shortcut_menu(None, e, w, cx);
                    })),
            )
            .into_any_element()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn conflict_previews_add_and_replace_without_changing_the_owner() {
        let base = Bindings::default();
        let window = Recording::BuiltIn(base.lookup("ctrl-n").unwrap());
        let tab = base.lookup("ctrl-t").unwrap();
        for index in [Some(0), None] {
            let mut editor = Editor::default();
            editor.begin(window, index, base.clone());
            let c = editor.capture.as_mut().unwrap();
            let edit = Edit::Bind(index, "ctrl-t".into());
            let sources = window.conflicts(&base, &edit);
            assert_eq!(sources.len(), 1);
            c.propose(edit, sources);
            let proposal = c.conflict.as_ref().unwrap();
            let (origin, prompt, confirm) = proposal.description(c, Language::English);
            assert!(origin.contains("Ctrl+T") && origin.contains("New Tab") && origin.contains("Default"));
            assert_eq!(prompt, "Use it for New Window instead?");
            assert_eq!(confirm, "Use for New Window");
            assert_eq!(
                proposal.keys,
                if index.is_some() {
                    vec!["ctrl-t"]
                } else {
                    vec!["ctrl-n", "ctrl-t"]
                }
            );
            assert_eq!(c.baseline.lookup("ctrl-t"), Some(tab));
            assert_eq!(window.keys(&c.baseline), ["ctrl-n"]);
            editor.cancel();
            assert!(!editor.busy());
        }
    }
}
