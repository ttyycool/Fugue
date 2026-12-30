//! Scheduled tasks use a fixed header and footer with an independently scrolling form.
use super::*;
use Field::*;

// SettingsFormSection is the scroll item. A Tab jump reveals the heading and
// the whole card, including conditional fields and the title preview.
struct Form<'a> {
    groups: Vec<(&'static str, Vec<gpui::Div>)>,
    reveal: Option<Field>,
    scroll: &'a gpui::ScrollHandle,
}

impl Form<'_> {
    fn section(&mut self, title: &'static str) {
        self.groups.push((title, Vec::new()));
    }

    fn row(&mut self, fields: &[Field], content: gpui::Div) {
        if self.reveal.is_some_and(|k| fields.contains(&k)) {
            self.scroll.scroll_to_item(self.groups.len() - 1);
        }
        self.groups.last_mut().unwrap().1.push(content.flex_shrink_0().w_full());
    }
}

impl FugueWorkspace {
    fn task_input(
        &self,
        key: Field,
        value: &str,
        hint: &str,
        cx: &Context<Self>,
    ) -> impl IntoElement {
        let t = self.theme();
        let active = self.services.focus == Some(key);
        div()
            .id(("task-input", key as usize))
            .h(px(25.))
            .min_w_0()
            .flex_1()
            .flex()
            .items_center()
            .px(px(7.))
            .rounded(px(6.))
            .bg(t.surface)
            .border_1()
            .border_color(if active {
                t.accent_solid
            } else {
                t.fg_alpha(0.15)
            })
            .cursor_text()
            .overflow_hidden()
            .when(key != Name, |d| d.font_family("Consolas"))
            .child(self.services.form_lines[key as usize].field(
                value,
                self.prefs.language.text(hint),
                active,
                false,
                false,
                12.,
                t,
            ))
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(move |v, e, _, cx| v.service_field_down(key, e, cx)),
            )
    }

    fn task_text_box(&self, key: Field, value: &str, cx: &Context<Self>) -> impl IntoElement {
        let t = self.theme();
        let mono = key == Script;
        let active = self.services.focus == Some(key);
        let hint = if mono {
            "#!/bin/bash\necho 1"
        } else {
            self.tr("Prompt or reminder message")
        };
        div()
            .id(("task-editor", key as usize))
            .w_full()
            .h(px(if mono { 108. } else { 168. }))
            .px(px(10.))
            .py(px(9.))
            .rounded(px(6.))
            .bg(t.surface)
            .border_1()
            .border_color(t.fg_alpha(0.16))
            .when(mono, |d| d.font_family("Consolas"))
            .cursor_text()
            .child(self.services.form_lines[key as usize].multiline(value, hint, active, mono, t))
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(move |v, e, _, cx| v.service_field_down(key, e, cx)),
            )
            .on_scroll_wheel(cx.listener(move |v, e: &gpui::ScrollWheelEvent, _, cx| {
                if v.services.form_lines[key as usize].scroll_rows(e.delta.pixel_delta(px(34.)).y) {
                    cx.stop_propagation();
                    cx.notify();
                }
            }))
    }

    #[cfg(all(windows, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn task_scroll_probe(&self, held: bool) -> (f32, f32, f32) {
        let s = &self.services;
        let b = s.task_scroll.bounds();
        assert_eq!(s.task_indicator.held(), held);
        let limit = f32::from(s.task_scroll.max_offset().height);
        assert!(limit > 0.);
        (f32::from(b.right()) - 6., f32::from(b.top()) + 15., -f32::from(s.task_scroll.offset().y) / limit)
    }

    fn task_release(&mut self, e: &gpui::MouseUpEvent, _: &mut Window, cx: &mut Context<Self>) {
        let s = &mut self.services;
        if s.task_indicator.held() {
            s.task_indicator.pointer(&s.task_scroll, e.position, true);
            cx.notify();
            return;
        }
        if let Some(selection) = s.current_task_error_selection() {
            selection.extend(e.position, cx);
            selection.drag = None;
        }
    }

    pub(in crate::workspace_view) fn task_sheet(
        &mut self,
        cx: &mut Context<Self>,
    ) -> Option<gpui::AnyElement> {
        if !self.search.server_only {
            self.prepare_task_preview(cx);
        }
        let s = &self.services;
        if s.dialog.is_some() {
            return self.schedule_overlay(cx);
        }
        if s.draft.is_none() && s.closing_task.is_none() {
            return self.task_popup(cx);
        }
        let d = s.draft.as_ref().or(s.closing_task.as_ref())?;
        if s.closing_task.is_some() {
            self.switches.pressed.cancel();
        }
        let t = self.theme();
        let defaults = Defaults::read(
            s.bot().map(|b| &b.schedule).unwrap_or(&Value::Null),
            self.prefs.language,
        );
        let local = presentation::local_zone();
        let placeholder = |text: &str| {
            self.tr("Leave blank to use default (%@)")
                .replace("%@", text)
        };
        let create = d.id.is_empty();
        let p = s.task_progress;
        // GPUI only knows the scroll direction after the first prepaint.
        // Keep the pending Tab target until the viewport has been measured.
        let reveal = if s.task_scroll.bounds().size.height > px(0.) {
            s.reveal_field.take()
        } else {
            None
        };
        let mut form = Form { groups: Vec::new(), reveal, scroll: &s.task_scroll };
        let row = |label| {
            div()
                .flex()
                .items_center()
                .min_h(px(25.))
                .gap(px(10.))
                .child(
                    div()
                        .w(px(120.))
                        .flex_shrink_0()
                        .text_size(px(13.))
                        .child(self.tr(label)),
                )
        };
        form.section("Task & Execution");
        form.row(
            &[Name],
            row("Name").child(self.task_input(Name, &d.name, "Task name", cx)),
        );
        form.row(
            &[],
            row("Delivery Mode").child(self.task_picker(Picker::Delivery, d, cx)),
        );
        if !d.notify {
            form.row(
                &[],
                row("Agent").child(self.task_picker(Picker::Agent, d, cx)),
            );
            form.row(
                &[Model, Effort],
                row("Model")
                    .child(self.task_input(Model, &d.model, "Optional", cx))
                    .child(div().w(px(52.)).child(self.tr("Effort")))
                    .child(
                        div()
                            .w(px(108.))
                            .flex()
                            .child(self.task_input(Effort, &d.effort, "Optional", cx)),
                    ),
            );
            form.row(
                &[Cwd],
                row("Working Directory").child(self.task_input(Cwd, &d.cwd, "~", cx)),
            );
        }
        form.section("Schedule");
        let (kind, expr, hint) = match d.trigger {
            Trigger::Cron => (Cron, &d.cron, "0 9 * * 1-5"),
            Trigger::Interval => (Minutes, &d.minutes, "60"),
            Trigger::Once => (At, &d.at, "2026-12-15 09:00"),
        };
        form.row(
            &[kind],
            row("Trigger").child(
                div().flex().flex_1().min_w_0().gap(px(8.))
                    .child(self.task_picker(Picker::Trigger, d, cx))
                    .child(self.task_input(kind, expr, hint, cx)),
            ),
        );
        if d.trigger == Trigger::Cron {
            form.row(
                &[Zone],
                row("Time Zone").child(self.task_input(
                    Zone,
                    &d.zone,
                    &placeholder(if defaults.zone.is_empty() {
                        local.as_str()
                    } else {
                        &defaults.zone
                    }),
                    cx,
                )),
            );
        }
        if d.trigger != Trigger::Once {
            form.row(
                &[],
                row("Work Calendar")
                    .child(self.task_picker(Picker::Calendar, d, cx))
                    .when(!d.calendar.is_empty(), |v| {
                        v.child(div().w(px(108.)).child(self.task_picker(Picker::Day, d, cx)))
                    }),
            );
        }
        form.section("Delivery Target & Title");
        form.row(
            &[Target],
            row("Target").child(
                div().flex_1().min_w_0().flex().flex_col().items_start().gap(px(6.))
                    .child(self.task_picker(Picker::Target, d, cx))
                    .when(d.target_mode == DeliveryTarget::Group, |v| {
                        v.child(self.schedule_group(Target, &d.target, cx).flex_none().w_full())
                    }),
            ),
        );
        form.row(
            &[Title],
            div()
                .child(row("Title Template").child(self.task_input(
                    Title,
                    &d.title,
                    &placeholder(&defaults.title),
                    cx,
                )))
                .when(!self.search.server_only, |v| {
                    v.child(self.task_preview_line(d, &defaults.title).mt(px(4.)).ml(px(130.)))
                }),
        );
        form.section("Prompt");
        form.row(
            &[Prompt],
            div().child(self.task_text_box(Prompt, &d.prompt, cx)),
        );
        form.section("Precondition");
        form.row(
            &[],
            self.toggle(
                "Enable precondition script",
                "Runs only when script output is exactly 1; any other output skips silently.",
                d.script_enabled,
                Action::ScriptEnabled,
                36.,
                cx,
            ).py(px(0.)).gap(px(16.)),
        );
        form.row(
            &[Script],
            div().child(self.task_text_box(Script, &d.script, cx)),
        );
        form.section("Runtime Options");
        form.row(
            &[],
            self.toggle(
                "Missed execution alert",
                "Send a Feishu alert card when a recurring trigger misses its catch-up window.",
                d.missed,
                Action::Missed,
                36.,
                cx,
            ).py(px(0.)).gap(px(16.)),
        );
        if !d.notify {
            form.row(
                &[],
                self.toggle(
                    "Silent execution",
                    "Do not post startup cards; only post when the agent calls fugue feishu send.",
                    d.silent,
                    Action::Silent,
                    36.,
                    cx,
                ).py(px(0.)).gap(px(16.)),
            );
            form.row(
                &[TaskIdle],
                row("Idle Tab Close (h)")
                    .child(div().flex().w(px(140.)).child(self.task_input(
                        TaskIdle,
                        &d.task_idle,
                        &self.tr("Default (%@h)").replace("%@", &defaults.idle),
                        cx,
                    )))
                    .child(div().flex_1().min_w_0().child(
                        self.detail(self.tr("Leave blank for default; 0 disables auto-close")),
                    )),
            );
        }
        let header = div()
            .w_full()
            .flex_shrink_0()
            .flex()
            .items_center()
            .gap(px(10.))
            .px(px(20.))
            .py(px(14.))
            .border_b_1()
            .border_color(t.fg_alpha(0.12))
            .child(
                div()
                    .size(px(28.))
                    .rounded(px(7.))
                    .flex_shrink_0()
                    .flex()
                    .items_center()
                    .justify_center()
                    .bg(gpui::linear_gradient(
                        180.,
                        gpui::linear_color_stop(rgb(0x598ffd), 0.),
                        gpui::linear_color_stop(rgb(0x385ce6), 1.),
                    ))
                    .child(hosts::symbol(
                        if create {
                            "M2 5Q2 3 4 3H15Q17 3 17 5V9 M10 17H4Q2 17 2 15V5 M2 8H17 M6 1V5 M13 1V5 M15 11V19 M11 15H19"
                        } else {
                            "M2 18L3 14L15 2Q16 1 17 2L18 3Q19 4 18 5L6 17Z M13 4L16 7"
                        },
                        gpui::white(),
                        16.,
                    )),
            )
            .child(
                div()
                    .flex()
                    .flex_col()
                    .gap(px(2.))
                    .child(
                        div()
                            .text_size(px(13.))
                            .line_height(px(16.))
                            .font_weight(FontWeight::SEMIBOLD)
                            .child(self.tr(if create { "New Scheduled Task" } else { "Edit Scheduled Task" })),
                    )
                    .when(!create, |h| {
                        h.child(self.detail(d.id.chars().take(8).collect::<String>()))
                    }),
            );
        let footer = div()
            .w_full()
            .flex_shrink_0()
            .flex()
            .items_center()
            .gap(px(10.))
            .px(px(20.))
            .py(px(12.))
            .border_t_1()
            .border_color(t.fg_alpha(0.12))
            .child(self.task_error_text(cx))
            .child(self.button("task-cancel", "Cancel", Action::Cancel, false, cx))
            .child(self.button(
                "task-save",
                if create { "Create Task" } else { "Save" },
                Action::SaveTask,
                true,
                cx,
            ));
        Some(
            div()
                .absolute()
                .inset_0()
                .occlude()
                .flex()
                .items_center()
                .justify_center()
                .p(px(12.))
                .bg(gpui::black().opacity(0.24 * p))
                .on_mouse_down(
                    MouseButton::Left,
                    cx.listener(|v, e: &MouseDownEvent, w, cx| {
                        let s = &mut v.services;
                        if s.draft.is_some() && s.task_menu.is_none()
                            && s.task_indicator.down(&s.task_scroll, e.position, w, cx)
                        {
                            cx.stop_propagation();
                            cx.notify();
                        } else if s.task_error_selection.take().is_some() {
                            cx.notify();
                        }
                    }),
                )
                .on_mouse_move(cx.listener(|v, e: &MouseMoveEvent, _, cx| {
                    let s = &mut v.services;
                    if e.pressed_button != Some(MouseButton::Left) {
                        s.task_indicator.cancel();
                    }
                    if s.task_menu.is_none() && s.task_indicator.pointer(&s.task_scroll, e.position, false) {
                        cx.notify();
                    }
                    if let Some(selection) = v.services.current_task_error_selection() {
                        selection.drag(e, cx);
                    }
                    if let Some((line, value, _)) = v.services.active_line() {
                        if line.drag(value, e) {
                            cx.notify();
                        }
                    }
                }))
                .on_mouse_up(MouseButton::Left, cx.listener(Self::task_release))
                .on_mouse_up_out(MouseButton::Left, cx.listener(Self::task_release))
                .child(
                    div()
                        .relative()
                        .id("task-sheet")
                        .w(px(600.))
                        .max_w_full()
                        .h_full()
                        .max_h(px(680.))
                        .bottom(px(18. * (1. - p)))
                        .opacity(p)
                        .rounded(px(14.))
                        .shadow_lg()
                        .overflow_hidden()
                        .border_1()
                        .border_color(t.fg_alpha(0.13))
                        .bg(t.window_surface)
                        .text_color(t.foreground)
                        .flex()
                        .flex_col()
                        .text_size(px(13.))
                        .child(header)
                        .child(
                            div().relative().flex_1().min_h_0().w_full().overflow_hidden()
                                .child(
                                    div()
                                        .id("task-scroll")
                                        .size_full()
                                        .overflow_y_scroll()
                                        .track_scroll(&s.task_scroll)
                                        .p(px(20.))
                                        .flex()
                                        .flex_col()
                                        .gap(px(20.))
                                        .children(form.groups.into_iter().map(|(title, rows)| {
                                            div().w_full().flex_shrink_0().flex().flex_col().gap(px(10.))
                                                .child(div().px(px(10.)).line_height(px(16.))
                                                    .font_weight(FontWeight::SEMIBOLD)
                                                    .child(self.tr(title)))
                                                .child(self.panel().py(px(11.)).flex().flex_col()
                                                    .gap(px(10.)).children(rows))
                                        })),
                                )
                                .children(s.task_indicator.render(&s.task_scroll, t.foreground)),
                        )
                        .child(footer),
                )
                .children(self.task_popup(cx))
                .when(s.closing_task.is_some(), |v| v.child(div().absolute().inset_0().occlude()))
                .into_any_element(),
        )
    }
}

// Selection lives with the displayed error, separately from any editable field.
pub(in crate::workspace_view::server_ui) struct ErrorSelection {
    text: String,
    anchor: usize,
    head: usize,
    drag: Option<history::LabelDrag>,
}
impl State {
    // A failed retry may replace the message without another mouse event.
    // Discard the old byte offsets and painted layout before dispatching
    // either a pointer event or a clipboard shortcut.
    pub(in crate::workspace_view::server_ui) fn current_task_error_selection(
        &mut self,
    ) -> Option<&mut ErrorSelection> {
        if let Some(selection) = &self.task_error_selection {
            if self.error.as_deref() != Some(selection.text.as_str()) {
                self.task_error_selection = None;
            }
        }
        self.task_error_selection.as_mut()
    }
}

#[cfg(test)]
#[test]
fn keyboard_reveal_skips_hidden_rows_and_wraps_between_cards() {
    let mut state = State {
        draft: Some(TaskDraft::read(&Value::Null, "codex")),
        focus: Some(Name),
        ..Default::default()
    };
    state.next_field(true);
    assert_eq!(state.reveal_field.take(), Some(TaskIdle));
    state.next_field(false);
    assert_eq!(state.reveal_field.take(), Some(Name));
    let draft = state.draft.as_mut().unwrap();
    draft.notify = true;
    draft.trigger = Trigger::Once;
    draft.target_mode = DeliveryTarget::Group;
    for field in [At, Target, Title, Prompt, Script, Name] {
        state.next_field(false);
        assert_eq!(state.focus, Some(field));
        assert_eq!(state.reveal_field.take(), Some(field));
    }
}

#[cfg(test)]
#[test]
fn replacing_or_clearing_a_task_error_drops_its_clipboard_selection() {
    let mut state = State::default();
    for replacement in [Some("新的错误".to_owned()), None] {
        state.error = Some("Invalid task".into());
        state.task_error_selection = Some(ErrorSelection {
            text: "Invalid task".into(), anchor: 8, head: 12, drag: None,
        });
        assert_eq!(state.current_task_error_selection().unwrap().range(), 8..12);
        state.error = replacement;
        assert!(state.current_task_error_selection().is_none());
        state.error = Some("Invalid task".into());
        assert!(state.current_task_error_selection().is_none());
    }
}

impl ErrorSelection {
    fn range(&self) -> std::ops::Range<usize> {
        self.anchor.min(self.head)..self.anchor.max(self.head)
    }
    pub(in crate::workspace_view::server_ui) fn key(
        &mut self,
        key: &gpui::Keystroke,
        cx: &mut Context<FugueWorkspace>,
    ) -> bool {
        if !key.modifiers.control {
            return false;
        }
        match key.key.as_str() {
            "a" => {
                self.drag = None;
                self.anchor = 0;
                self.head = self.text.len();
                cx.notify();
            }
            "c" => {
                if !self.range().is_empty() {
                    cx.write_to_clipboard(ClipboardItem::new_string(
                        self.text[self.range()].to_owned(),
                    ));
                }
            }
            _ => return false,
        }
        true
    }
    fn drag(&mut self, e: &MouseMoveEvent, cx: &mut Context<FugueWorkspace>) {
        if e.pressed_button != Some(MouseButton::Left) {
            self.drag = None;
            return;
        }
        self.extend(e.position, cx);
    }

    fn extend(&mut self, position: gpui::Point<gpui::Pixels>, cx: &mut Context<FugueWorkspace>) {
        if let Some(drag) = &self.drag {
            if drag.extend(&self.text, position, &mut self.anchor, &mut self.head) {
                cx.notify();
            }
        }
    }
}

impl FugueWorkspace {
    fn task_error_text(&self, cx: &Context<Self>) -> gpui::Div {
        let region = div()
            .flex_1()
            .min_w_0()
            .text_color(rgb(0xd94242))
            .text_size(px(11.5))
            .line_clamp(3);
        let Some(message) = self.services.error.clone() else {
            return region;
        };
        let selected = self
            .services
            .task_error_selection
            .as_ref()
            .filter(|selection| selection.text == message)
            .map(ErrorSelection::range)
            .filter(|range| !range.is_empty());
        let text = gpui::StyledText::new(message.clone()).with_highlights(selected.map(|range| {
            (
                range,
                gpui::HighlightStyle {
                    background_color: Some(self.theme().accent_solid.opacity(0.28)),
                    ..Default::default()
                },
            )
        }));
        let layout = text.layout().clone();
        region.cursor_text().child(text).on_mouse_down(
            MouseButton::Left,
            cx.listener(move |v, e: &MouseDownEvent, _, cx| {
                if v.services.error.as_ref() != Some(&message) {
                    return;
                }
                let previous = v.services.task_error_selection.as_ref()
                    .filter(|s| s.text == message).map(|s| s.anchor);
                let (drag, anchor, head) = history::LabelDrag::begin(&layout, &message, e, previous);
                v.services.blur_line();
                v.services.focus = None;
                v.services.task_error_selection = Some(ErrorSelection {
                    text: message.clone(),
                    anchor,
                    head,
                    drag: Some(drag),
                });
                cx.stop_propagation();
                cx.notify();
            }),
        )
    }
}

#[cfg(all(windows, feature = "visual-tests"))]
impl FugueWorkspace {
    pub(super) fn selected_task_error(&self) -> &str {
        let selected = self
            .services
            .task_error_selection
            .as_ref()
            .expect("dragged error");
        &selected.text[selected.range()]
    }
}
