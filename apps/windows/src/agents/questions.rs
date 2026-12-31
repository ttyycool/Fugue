//! One answer form per terminal or hosted request, separate from chat history.
use super::composer::Draft;
use super::*;
use crate::terminal::transcript::questions::{Picker, Question, Reply, Request};
use std::sync::atomic::AtomicBool;

impl Conversation {
    pub(super) fn request(&self) -> Option<&Request> {
        self.snapshot
            .questions
            .as_ref()
            .or(self.screen_question.as_ref())
    }
    // A visible question takes space even when it permits terminal input.
    pub(super) fn prompt_gate_visible(&self) -> bool {
        self.snapshot.gated || self.dialog.is_some()
            || self.snapshot.approval.is_some() || self.request().is_some()
    }
    pub(super) fn terminal_blocked(&self) -> bool {
        self.dialog.is_some() || self.request().is_some_and(Request::blocks_prompt)
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Debug, Default)]
enum Status {
    #[default]
    Ready,
    Sending,
    Failed,
    Answered,
}

struct Answer {
    selected: Option<usize>,
    checked: std::collections::BTreeSet<usize>,
    custom: Option<Draft>,
}
impl Answer {
    fn new(q: &Question) -> Self {
        Self {
            selected: Some(0),
            checked: Default::default(),
            custom: q.custom.then(|| {
                let mut d = Draft::filter();
                d.secret = q.secret;
                d
            }),
        }
    }
    fn reply(&self, q: &Question) -> Reply {
        let custom = self
            .custom
            .as_ref()
            .map(|d| {
                d.text
                    .lines()
                    .collect::<Vec<_>>()
                    .join(" ")
                    .trim()
                    .to_owned()
            })
            .filter(|s| !s.is_empty());
        let selected = if q.multi {
            self.checked.iter().copied().collect()
        } else if custom.is_some() {
            vec![]
        } else {
            self.selected.into_iter().collect()
        };
        Reply { selected, custom }
    }
    fn value(&self, q: &Question) -> String {
        self.custom
            .as_ref()
            .map(|d| d.text.trim())
            .filter(|s| !s.is_empty())
            .or_else(|| q.options.get(self.selected?).map(|o| o.label.as_str()))
            .unwrap_or("ok")
            .to_owned()
    }
}

pub(super) struct Form {
    instance: Uuid,
    active: Arc<AtomicBool>,
    request: Request,
    answers: Vec<Answer>,
    focused: Option<usize>,
    blink: settings_line::CaretTimer,
    scroll: ScrollHandle,
    status: Status,
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    captured: Option<Vec<serde_json::Value>>,
}
impl Drop for Form {
    fn drop(&mut self) {
        self.active.store(false, Ordering::Release);
    }
}
impl Form {
    fn new(request: &Request) -> Self {
        Self {
            instance: if request.picker.is_some() {
                Uuid::new_v4()
            } else {
                request.instance
            },
            active: Arc::new(AtomicBool::new(true)),
            request: request.clone(),
            answers: request
                .questions
                .iter()
                .map(|q| {
                    let mut a = Answer::new(q);
                    if request.picker.is_some() {
                        a.selected = None;
                    }
                    a
                })
                .collect(),
            focused: None,
            blink: Default::default(),
            scroll: Default::default(),
            status: Status::Ready,
            #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
            captured: None,
        }
    }
    fn editable(&self) -> bool {
        matches!(self.status, Status::Ready | Status::Failed)
    }
    fn field(&self) -> Option<&Draft> {
        self.answers.get(self.focused?)?.custom.as_ref()
    }
    pub(super) fn editor_for(&mut self, request: Option<&Request>) -> Option<&mut Draft> {
        (request? == &self.request)
            .then(|| self.field_mut())
            .flatten()
    }
    fn field_mut(&mut self) -> Option<&mut Draft> {
        self.answers.get_mut(self.focused?)?.custom.as_mut()
    }
    fn blur(&mut self) -> bool {
        let mut cancel = false;
        if let Some(d) = self.field_mut() {
            cancel = d.line.composition_id().is_some();
            d.line.blur();
        }
        self.focused = None;
        self.blink.stop();
        cancel
    }
    fn clear_private(&mut self) {
        for (q, a) in self.request.questions.iter().zip(&mut self.answers) {
            if q.secret {
                *a = Answer::new(q);
            }
        }
    }
    fn values(&self) -> Vec<String> {
        self.answers
            .iter()
            .zip(&self.request.questions)
            .map(|(a, q)| a.value(q))
            .collect()
    }
    fn complete(&self) -> bool {
        self.request.picker.is_none()
            || self
                .answers
                .iter()
                .zip(&self.request.questions)
                .all(|(a, q)| {
                    a.custom.as_ref().is_some_and(|d| !d.text.trim().is_empty())
                        || if q.multi {
                            !a.checked.is_empty()
                        } else {
                            a.selected.is_some()
                        }
                })
    }
    fn replies(&self) -> Vec<Reply> {
        self.answers
            .iter()
            .zip(&self.request.questions)
            .map(|(a, q)| a.reply(q))
            .collect()
    }
    fn begin(&mut self) -> Option<Vec<String>> {
        if !self.editable()
            || !self.complete()
            || self
                .field()
                .is_some_and(|d| d.line.composition_id().is_some())
        {
            return None;
        }
        self.blur();
        self.status = Status::Sending;
        Some(self.values())
    }
    fn choose(&mut self, i: usize, option: usize) {
        if self.editable()
            && self
                .request
                .questions
                .get(i)
                .is_some_and(|q| option < q.options.len())
        {
            let a = &mut self.answers[i];
            if self.request.questions[i].multi {
                if !a.checked.insert(option) {
                    a.checked.remove(&option);
                }
            } else {
                a.selected = Some(option);
                if self.request.picker.is_some() {
                    a.custom = Some(Draft::filter());
                }
            }
        }
    }
    fn next_field(&mut self, back: bool) {
        let Some(mut i) = self.focused else {
            return;
        };
        self.blur();
        let len = self.answers.len();
        for _ in 0..len {
            i = if back {
                (i + len - 1) % len
            } else {
                (i + 1) % len
            };
            if let Some(d) = &mut self.answers[i].custom {
                self.focused = Some(i);
                d.line.focus(&d.text, false);
                self.scroll.scroll_to_item(i);
                return;
            }
        }
    }
}

impl Agents {
    pub(super) fn leave_questions(&mut self) {
        if let Some(form) = self.selection.and_then(|k| self.forms.get_mut(&k)) {
            self.composer.cancel_ime |= form.blur();
            form.clear_private();
            if form.request.picker.is_some() && form.status == Status::Sending {
                form.active.store(false, Ordering::Release);
                form.active = Arc::new(AtomicBool::new(true));
                form.status = Status::Failed;
            }
        }
    }
    pub(super) fn sync_questions(&mut self, pane: &TerminalPane, cx: &mut Context<Self>) {
        let Some(key) = self.selection else { return };
        let state = &self.thread.snapshot;
        // During a stepped answer the custom editor may temporarily replace the
        // whole picker. Keep its form alive until delivery or cancellation.
        if self.thread.screen_question.is_some()
            && self
                .current_form()
                .is_some_and(|f| f.status == Status::Sending)
        {
            return;
        }
        let screen_question = if !self.thread.side_panel
            && state.questions.is_none()
            && state.hosted.is_none()
            && state.approval.is_none()
            && !state.pending_question
        {
            pane.agent()
                .and_then(|agent| Request::from_screen(&agent.program, &self.screen.text))
        } else {
            None
        };
        let changed = self.thread.screen_question != screen_question;
        if changed {
            self.thread.screen_question = screen_question;
            cx.notify();
        }
        let req = self.thread.request();
        if (req.is_some() || self.thread.loaded.is_some() || changed)
            && self.forms.get(&key).map(|f| &f.request) != req
        {
            self.update_questions(key, req.cloned().as_ref());
        }
    }
    fn update_questions(&mut self, key: Key, request: Option<&Request>) {
        if self.forms.get(&key).map(|f| &f.request) == request {
            return;
        }
        if let Some(mut old) = self.forms.remove(&key) {
            self.composer.cancel_ime |= old.blur();
        }
        if let Some(r) = request {
            self.forms.insert(key, Form::new(r));
        }
    }
    fn current_form(&self) -> Option<&Form> {
        let r = self.thread.request()?;
        self.forms.get(&self.selection?).filter(|f| &f.request == r)
    }
    fn current_form_mut(&mut self) -> Option<&mut Form> {
        let r = self.thread.request()?;
        self.forms
            .get_mut(&self.selection?)
            .filter(|f| &f.request == r)
    }
    pub(super) fn question_editor(&self) -> Option<&Draft> {
        self.current_form()?.field()
    }
    pub(super) fn question_editor_mut(&mut self) -> Option<&mut Draft> {
        self.current_form_mut()?.field_mut()
    }
    pub(super) fn question_blink(&mut self, w: &Window, cx: &mut Context<Self>) {
        if self.composer.focused
            || self.drawer.editing
            || self.inspector.editing
            || self.search.is_some()
            || self.pending.picker.is_some()
        {
            if let Some(f) = self.current_form_mut() {
                let cancel = f.blur();
                self.composer.cancel_ime |= cancel;
            }
            return;
        }
        if let Some(f) = self.current_form_mut() {
            let next = f
                .field()
                .filter(|_| w.is_window_active())
                .and_then(|d| d.line.caret_phase().1);
            f.blink.schedule(next, cx);
        }
    }
    pub(super) fn question_key(
        &mut self,
        e: &KeyDownEvent,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> bool {
        if self.question_editor().is_none() {
            return false;
        }
        #[cfg(windows)]
        crate::terminal::ime::finish_if_ended(self, w, cx);
        let k = &e.keystroke;
        let shortcut = self.send_shortcut;
        let Some(f) = self.current_form_mut() else {
            return false;
        };
        let instance = f.instance;
        let Some(d) = f.field_mut() else {
            return false;
        };
        if d.line.composition_id().is_some() {
            if matches!(k.key.as_str(), "enter" | "up" | "down" | "escape" | "tab") {
                cx.stop_propagation();
            }
            return true;
        }
        match k.key.as_str() {
            "enter" => {
                match shortcut.action(k.modifiers, true) {
                    ReturnAction::Submit if !e.is_held && (!d.text.trim().is_empty() || f.request.picker.is_some()) => {
                        self.send_answers(instance, cx);
                    }
                    ReturnAction::Pass => return false,
                    _ => {}
                }
            }
            "escape" => {
                f.blur();
            }
            "tab" => f.next_field(k.modifiers.shift),
            "l" if k.modifiers.control => {
                f.blur();
                return false;
            }
            _ => {
                if d.line.key(&mut d.text, k, d.secret, cx).is_none() {
                    return !k.modifiers.control;
                }
            }
        }
        cx.notify();
        cx.stop_propagation();
        true
    }
    fn finish_answers(&mut self, key: Key, instance: Uuid, ok: bool, cx: &mut Context<Self>) {
        let Some(f) = self
            .forms
            .get_mut(&key)
            .filter(|f| f.instance == instance && f.status == Status::Sending)
        else {
            return;
        };
        if ok {
            f.status = Status::Answered;
            f.answers.clear();
        } else {
            f.status = Status::Failed;
        }
        if self.selection == Some(key)
            && self.current_form().is_some_and(|f| f.instance == instance)
        {
            self.thread.pending = None;
            self.thread.loaded = None;
            self.thread.dialog_rev = None;
            self.read_current(cx);
            cx.notify();
        }
    }
    fn send_picker(&mut self, instance: Uuid, skip: bool, cx: &mut Context<Self>) {
        let Some(key) = self.selection else { return };
        let Some(pane) = self.current().and_then(|r| r.pane.upgrade()) else {
            return;
        };
        let Some(agent) = pane.agent() else { return };
        let target = self.thread.target.clone();
        if pane.transcript_target() != target || self.thread.dialog.is_some() {
            return;
        }
        let Some(f) = self
            .current_form_mut()
            .filter(|f| f.instance == instance && f.editable())
        else {
            return;
        };
        if skip {
            if !f.request.picker.is_some_and(Picker::skip) {
                return;
            }
            let cancel = f.blur();
            self.composer.cancel_ime |= cancel;
        } else if f.begin().is_none() {
            return;
        }
        let Some(f) = self.current_form_mut() else {
            return;
        };
        f.status = Status::Sending;
        let epoch = pane.input_epoch();
        let (req, active, replies) = (f.request.clone(), f.active.clone(), f.replies());
        cx.notify();
        let job = crate::remote::runtime().spawn_blocking(move || {
            pane.answer_picker(
                target.as_ref(),
                &agent,
                epoch,
                &active,
                &req,
                &replies,
                skip,
            )
        });
        cx.spawn(async move |weak, cx| {
            let ok = job.await.unwrap_or(false);
            let _ = weak.update(cx, |v, cx| v.finish_answers(key, instance, ok, cx));
        })
        .detach();
    }
    fn send_answers(&mut self, instance: Uuid, cx: &mut Context<Self>) {
        if self
            .current_form()
            .is_some_and(|f| f.request.picker.is_some())
        {
            self.send_picker(instance, false, cx);
            return;
        }
        let Some(key) = self.selection else {
            return;
        };
        if !self
            .current_form()
            .is_some_and(|f| f.instance == instance && f.editable())
        {
            return;
        }
        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
        if let Some(f) = self.current_form_mut().filter(|f| f.captured.is_some()) {
            if let Some(values) = f.begin() {
                let p = f.request.params("block:focus", &values).unwrap();
                f.captured.as_mut().unwrap().push(p);
                cx.notify();
            }
            return;
        }
        let Some(target) = self.thread.target.clone() else {
            return;
        };
        let Some(pane) = self.current().and_then(|r| r.pane.upgrade()) else {
            return;
        };
        if pane.transcript_target().as_ref() != Some(&target) {
            return;
        }
        let Some(f) = self.current_form_mut() else {
            return;
        };
        let Some(answers) = f.begin() else {
            return;
        };
        let req = f.request.clone();
        cx.notify();
        let job = crate::remote::runtime().spawn_blocking(move || {
            pane.transcript_target().as_ref() == Some(&target) && target.answer(&req, &answers)
        });
        cx.spawn(async move |weak, cx| {
            let ok = job.await.unwrap_or(false);
            let _ = weak.update(cx, |v, cx| v.finish_answers(key, instance, ok, cx));
        })
        .detach();
    }
}

fn question_icon(ink: Hsla) -> impl IntoElement {
    div()
        .relative()
        .w(px(14.))
        .h(px(14.))
        .child(
            div()
                .absolute()
                .top(px(0.))
                .left(px(0.))
                .w(px(14.))
                .h(px(12.))
                .border_1()
                .rounded(px(4.))
                .border_color(ink)
                .flex()
                .items_center()
                .justify_center()
                .text_color(ink)
                .text_size(px(9.))
                .line_height(px(10.))
                .font_weight(gpui::FontWeight::BOLD)
                .child("?"),
        )
        .child(
            gpui::canvas(
                |_, _, _| (),
                move |b, _, w, _| {
                    let mut line = gpui::PathBuilder::stroke(px(1.));
                    for (i, (x, y)) in [(3., 11.), (3., 13.5), (6., 11.)].into_iter().enumerate() {
                        let pt = b.origin + gpui::point(px(x), px(y));
                        if i == 0 {
                            line.move_to(pt)
                        } else {
                            line.line_to(pt)
                        }
                    }
                    if let Ok(s) = line.build() {
                        w.paint_path(s, ink);
                    }
                },
            )
            .absolute()
            .inset_0(),
        )
}

pub(super) fn text_height(
    text: &str,
    size: f32,
    line: f32,
    width: f32,
    bold: bool,
    w: &Window,
) -> f32 {
    let mut run = w.text_style().to_run(text.len());
    if bold {
        run.font.weight = gpui::FontWeight::SEMIBOLD;
    }
    w.text_system()
        .shape_text(
            text.to_string().into(),
            px(size),
            &[run],
            Some(px(width.max(1.))),
            None,
        )
        .map(|rows| {
            rows.iter()
                .map(|r| r.wrap_boundaries.len() + 1)
                .sum::<usize>()
                .max(1) as f32
                * line
        })
        .unwrap_or(line)
}

impl Agents {
    fn custom_answer(
        &self,
        form: &Form,
        i: usize,
        d: &Draft,
        p: Palette,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        let instance = form.instance;
        let focused = form.focused == Some(i);
        let target = cx.entity();
        let focus = self.focus.clone();
        let mut theme = self.theme;
        theme.foreground = p.ink;
        theme.accent_solid = p.accent();
        let hint = match (
            form.request.picker.is_some(),
            form.request.questions[i].multi,
            self.language.is_chinese(),
        ) {
            (true, true, true) => "另外写一个（会一起选上）…",
            (true, true, false) => "Add another answer to your selections…",
            (true, false, true) => "或者输入自己的回答…",
            (true, false, false) => "Or type your own answer…",
            (_, _, true) => "或者输入自定义回复…",
            (_, _, false) => "Or enter a custom reply…",
        };
        div()
            .id(("answer-input", i))
            .w_full()
            .h(px(35.))
            .flex_shrink_0()
            .relative()
            .flex()
            .items_center()
            .rounded(px(8.))
            .bg(p.card())
            .border(px(if focused { 1.5 } else { 1. }))
            .border_color(if focused {
                p.accent()
            } else {
                p.ink.opacity(0.15)
            })
            .px(px(11.))
            .child(
                d.line
                    .field(&d.text, hint, focused, d.secret, false, 12.5, theme),
            )
            .when(focused, |s| {
                s.child(
                    gpui::canvas(
                        |_, _, _| (),
                        move |bounds, _, w, cx| {
                            w.handle_input(&focus, ElementInputHandler::new(bounds, target), cx);
                        },
                    )
                    .absolute()
                    .inset_0(),
                )
                .on_mouse_down_out(cx.listener(move |v, _, _, cx| {
                    if let Some(f) = v
                        .current_form_mut()
                        .filter(|f| f.instance == instance && f.focused == Some(i))
                    {
                        let cancel = f.blur();
                        v.composer.cancel_ime |= cancel;
                        cx.notify();
                    }
                }))
            })
            .when(form.editable(), |s| {
                s.cursor_text().on_mouse_down(
                    MouseButton::Left,
                    cx.listener(move |v, e: &MouseDownEvent, w, cx| {
                        if !v
                            .current_form()
                            .is_some_and(|f| f.instance == instance && f.editable())
                        {
                            return;
                        }
                        v.focus.focus(w);
                        v.composer.blur();
                        v.drawer.blur();
                        v.inspector.blur();
                        v.thread.timeline.clear();
                        v.inspector.preview.file_text.clear();
                        v.inspector.preview.source_text.clear();
                        let f = v.current_form_mut().unwrap();
                        f.focused = Some(i);
                        if let Some(d) = f.field_mut() {
                            d.line.down(&d.text, e);
                        }
                        cx.stop_propagation();
                        cx.notify();
                    }),
                )
            })
            .into_any_element()
    }

    fn question_section(
        &self,
        form: &Form,
        i: usize,
        width: f32,
        p: Palette,
        w: &Window,
        cx: &mut Context<Self>,
    ) -> (f32, gpui::AnyElement) {
        let q = &form.request.questions[i];
        let a = &form.answers[i];
        let instance = form.instance;
        let mut header = div()
            .flex()
            .items_center()
            .gap(px(6.))
            .flex_shrink_0()
            .w_full();
        let mut text_width = width;
        if !q.header.is_empty() {
            let mut run = w.text_style().to_run(q.header.len());
            run.font.weight = gpui::FontWeight::SEMIBOLD;
            let badge = (f32::from(
                w.text_system()
                    .shape_line(q.header.clone().into(), px(10.5), &[run], None)
                    .width,
            ) + 16.)
                .min(width * 0.37);
            text_width -= badge + 6.;
            header = header.child(
                div()
                    .w(px(badge))
                    .h(px(18.))
                    .flex_shrink_0()
                    .px(px(7.))
                    .rounded_full()
                    .bg(p.accent().opacity(0.1))
                    .text_size(px(10.5))
                    .text_color(p.accent())
                    .font_weight(gpui::FontWeight::SEMIBOLD)
                    .truncate()
                    .child(q.header.clone()),
            );
        }
        if q.multi {
            text_width -= 100.;
        }
        let mut h = text_height(&q.text, 12.8, 18., text_width, true, w);
        header = header.h(px(h)).child(
            div()
                .flex_1()
                .min_w_0()
                .whitespace_normal()
                .text_size(px(12.8))
                .line_height(px(18.))
                .font_weight(gpui::FontWeight::SEMIBOLD)
                .text_color(p.ink)
                .child(q.text.clone()),
        );
        if q.multi {
            header = header.child(
                div()
                    .flex_shrink_0()
                    .text_size(px(10.5))
                    .text_color(p.tertiary())
                    .child(if self.language.is_chinese() {
                        "可多选"
                    } else {
                        "Select multiple"
                    }),
            );
        }
        let mut section = div()
            .w_full()
            .flex()
            .flex_col()
            .gap(px(6.))
            .flex_shrink_0()
            .child(header);
        for (n, choice) in q.options.iter().enumerate() {
            let chosen = if q.multi {
                a.checked.contains(&n)
            } else {
                a.selected == Some(n)
                    && (form.request.picker.is_none()
                        || a.custom.as_ref().is_none_or(|d| d.text.trim().is_empty()))
            };
            let mut labels = div()
                .flex()
                .flex_col()
                .flex_1()
                .min_w_0()
                .whitespace_normal()
                .gap(px(1.))
                .child(
                    div()
                        .text_size(px(12.2))
                        .font_weight(gpui::FontWeight::MEDIUM)
                        .text_color(p.ink)
                        .line_height(px(17.))
                        .child(choice.label.clone()),
                );
            let mut height = 14. + text_height(&choice.label, 12.2, 17., width - 40., true, w);
            if !choice.description.is_empty() {
                height += 1. + text_height(&choice.description, 11., 15., width - 40., false, w);
                labels = labels.child(
                    div()
                        .text_size(px(11.))
                        .line_height(px(15.))
                        .text_color(p.tertiary())
                        .child(choice.description.clone()),
                );
            }
            h += height + 6.;
            let radio = div()
                .size(px(12.))
                .mt(px(2.))
                .flex_shrink_0()
                .when(q.multi, |s| s.rounded(px(2.5)))
                .when(!q.multi, |s| s.rounded_full())
                .border(px(1.2))
                .border_color(if chosen { p.accent() } else { p.tertiary() })
                .flex()
                .items_center()
                .justify_center()
                .when(chosen && !q.multi, |s| {
                    s.child(div().rounded_full().size(px(6.)).bg(p.accent()))
                })
                .when(chosen && q.multi, |s| {
                    s.bg(p.accent()).child(crate::chrome::toolbar::sized_glyph(
                        "switcher-check",
                        p.raised(),
                        false,
                        9.,
                    ))
                });
            section = section.child(
                div()
                    .id(gpui::ElementId::Name(
                        format!("question-{instance}-{i}-{n}").into(),
                    ))
                    .flex()
                    .w_full()
                    .flex_shrink_0()
                    .h(px(height))
                    .gap(px(8.))
                    .px(px(9.))
                    .py(px(6.))
                    .rounded(px(8.))
                    .border_1()
                    .border_color(if chosen {
                        p.accent().opacity(0.55)
                    } else {
                        p.selected
                    })
                    .bg(if chosen { p.selected } else { p.card() })
                    .child(radio)
                    .child(labels)
                    .when(form.editable(), |s| {
                        s.cursor_pointer()
                            .active(|s| s.opacity(0.7))
                            .on_click(cx.listener(move |v, _, _, cx| {
                                if let Some(f) =
                                    v.current_form_mut().filter(|f| f.instance == instance)
                                {
                                    f.choose(i, n);
                                    cx.notify();
                                }
                            }))
                    }),
            );
        }
        if let Some(d) = &a.custom {
            h += 41.;
            section = section.child(self.custom_answer(form, i, d, p, cx));
        }
        (h, section.h(px(h)).into_any_element())
    }
}

impl Agents {
    pub(super) fn question_card(
        &self,
        width: f32,
        occupied: f32,
        p: Palette,
        w: &Window,
        cx: &mut Context<Self>,
    ) -> (f32, Option<gpui::AnyElement>) {
        if self.thread.dialog.is_some() {
            return (0., None);
        }
        let Some(f) = self.current_form().filter(|f| f.status != Status::Answered) else {
            return (0., None);
        };
        let instance = f.instance;
        let zh = self.language.is_chinese();
        let busy = f.status == Status::Sending;
        let ready = !busy && f.complete();
        let picker = f.request.picker;
        let can_skip = picker.is_some_and(Picker::skip);
        let caption = picker.map(|kind| {
            let name = kind.name();
            match (zh, kind.asynchronous()) {
                (true, true) => format!("{name} 在等你回答"),
                (false, true) => format!("{name} is waiting for your answer"),
                (true, false) => format!("{name} 在终端里提问"),
                (false, false) => format!("{name} is asking in the terminal"),
            }
        });
        let hint = picker.map(|kind| {
            let name = kind.name();
            match (zh, kind.asynchronous()) {
                (true, true) => format!("回答会作为一条消息发给 {name}"),
                (false, true) => format!("Your reply will be sent as a message to {name}"),
                (true, false) => format!("回答会输入到终端里 {name} 的选择器"),
                (false, false) => format!("Answers go to the {name} picker in the terminal"),
            }
        });
        let mut height = 0.;
        let mut body = div()
            .id(gpui::ElementId::Name(
                format!("questions-{instance}").into(),
            ))
            .track_scroll(&f.scroll)
            .overflow_y_scroll()
            .w_full()
            .flex_shrink_0()
            .flex()
            .flex_col()
            .gap(px(11.));
        for i in 0..f.request.questions.len() {
            let (h, row) = self.question_section(f, i, width - 34., p, w, cx);
            height += h + if i == 0 { 0. } else { 11. };
            body = body.child(row);
        }
        let viewport = f32::from(w.viewport_size().height);
        let cap = if picker.is_some() {
            440.
        } else {
            viewport * 0.46
        };
        let extra = if picker.is_some() { 29. } else { 0. };
        let visible = height.min(cap.min(viewport - occupied - 230. - extra).max(70.));
        let card_h = 26. + visible + 11. + 30. + extra;
        let (bg, fg) = if self.theme.dark {
            (0xf3f4f6, 0x0a0a0c)
        } else {
            (0x141518, 0xffffff)
        };
        let label = match (busy, zh) {
            (true, true) => "提交中…",
            (true, false) => "Sending…",
            (false, true) if f.request.next() => "下一题",
            (false, false) if f.request.next() => "Next",
            (false, true) if picker.is_some() => "提交回答",
            (false, false) if picker.is_some() => "Submit answers",
            (false, true) => "提交回复",
            (false, false) => "Submit reply",
        };
        let help = format!("{label} ({})", self.send_shortcut.key());
        let button = div()
            .id(gpui::ElementId::Name(
                format!("question-submit-{instance}").into(),
            ))
            .flex_shrink_0()
            .px(px(14.))
            .h(px(30.))
            .flex()
            .items_center()
            .justify_center()
            .rounded(px(8.))
            .text_size(px(12.))
            .font_weight(gpui::FontWeight::SEMIBOLD)
            .text_color(rgb(fg))
            .bg(rgb(bg))
            .child(label)
            .when(!busy, |s| s.deck_help(help.clone()))
            .when(!ready, |s| s.opacity(if busy { 0.55 } else { 0.45 }))
            .when(ready, |s| {
                s.cursor_pointer()
                    .hover(|s| s.opacity(0.84))
                    .active(|s| s.opacity(0.68))
                    .on_click(cx.listener(move |v, _, _, cx| v.send_answers(instance, cx)))
            });
        let card = div()
            .relative()
            .flex()
            .flex_col()
            .gap(px(11.))
            .w(px(width))
            .h(px(card_h))
            .mb(px(8.))
            .pl(px(18.))
            .pr(px(14.))
            .py(px(12.))
            .bg(p.raised())
            .rounded(px(12.))
            .border_1()
            .border_color(p.ink.opacity(0.15))
            .shadow(vec![gpui::BoxShadow {
                color: hsla(0., 0., 0., if self.theme.dark { 0.3 } else { 0.06 }),
                offset: gpui::point(px(0.), px(2.)),
                blur_radius: px(10.),
                spread_radius: px(0.),
            }])
            .child(
                div()
                    .absolute()
                    .left(px(8.))
                    .top(px(10.))
                    .bottom(px(10.))
                    .w(px(3.))
                    .rounded_full()
                    .bg(p.accent()),
            )
            .when_some(caption, |s, text| {
                s.child(
                    div()
                        .flex_shrink_0()
                        .flex()
                        .items_center()
                        .gap(px(6.))
                        .h(px(18.))
                        .text_size(px(11.))
                        .font_weight(gpui::FontWeight::MEDIUM)
                        .text_color(p.tertiary())
                        .child(question_icon(p.accent()))
                        .child(text),
                )
            })
            .child(body.h(px(visible)).when(busy, |s| s.opacity(0.65)))
            .child(Self::rail(&f.scroll, RailAxis::Vertical, p, cx))
            .child(
                div()
                    .h(px(30.))
                    .flex()
                    .items_center()
                    .gap(px(8.))
                    .child(
                        div()
                            .flex_1()
                            .min_w_0()
                            .truncate()
                            .text_size(px(11.5))
                            .text_color(rgb(if self.theme.dark { 0xf87171 } else { 0xdc2626 }))
                            .when_some(hint.filter(|_| f.status != Status::Failed), |s, value| {
                                s.text_size(px(10.5)).text_color(p.tertiary()).child(value)
                            })
                            .when(f.status == Status::Failed, |s| {
                                s.child(if zh {
                                    "回复未确认，请先核对终端。"
                                } else {
                                    "Reply unconfirmed. Check the terminal."
                                })
                            }),
                    )
                    .when(can_skip, |s| {
                        s.child(
                            div()
                                .id(gpui::ElementId::Name(
                                    format!("question-skip-{instance}").into(),
                                ))
                                .h(px(30.))
                                .px(px(11.))
                                .rounded(px(8.))
                                .border_1()
                                .border_color(p.selected)
                                .bg(p.hover)
                                .text_size(px(12.))
                                .font_weight(gpui::FontWeight::MEDIUM)
                                .text_color(p.muted)
                                .flex()
                                .flex_shrink_0()
                                .items_center()
                                .child(if zh { "跳过" } else { "Skip" })
                                .when(busy, |s| s.opacity(0.55))
                                .when(!busy, |s| {
                                    s.cursor_pointer()
                                        .hover(|s| s.opacity(0.8))
                                        .active(|s| s.opacity(0.65))
                                        .on_click(cx.listener(move |v, _, _, cx| {
                                            v.send_picker(instance, true, cx)
                                        }))
                                }),
                        )
                    })
                    .child(button),
            );
        (card_h + 8., Some(card.into_any_element()))
    }
}

#[cfg(any(test, all(windows, debug_assertions, feature = "visual-tests")))]
fn sample(instance: Uuid, private: bool) -> crate::terminal::transcript::composer::Snapshot {
    crate::terminal::transcript::composer::Snapshot::read(&serde_json::json!({
        "source":"track_a_app_server","conversation_id":"hosted-fixture","activity":"waiting_for_user",
        "composer":{"provider":"codex","model":"codex","reasoning_effort":"medium","thread_id":"hosted-fixture",
        "plan":[{"step":"Confirm the window layout","status":"in_progress"},{"step":"Review changes","status":"pending"}],
        "request":{"instance":instance,"pending":{"id":"17","kind":"user_input","method":"item/tool/requestUserInput",
        "questions":[{"id":"area","header":"Layout","question":"Which part should we review first?",
            "options":[{"label":"Title bar","description":"Check dragging and window controls."},{"label":"Corners","description":"Compare all four edges at the current scale."}],"is_other":true},
            {"id":"note","header":"Notes","question":"Anything else to check?","is_secret":private}]}}}
    }))
}

#[cfg(any(test, all(windows, debug_assertions, feature = "visual-tests")))]
fn sample_multi() -> crate::terminal::transcript::composer::Snapshot {
    crate::terminal::transcript::composer::Snapshot::read(&serde_json::json!({
        "source":"track_a_claude","conversation_id":"review","pending_question":{"tool_use_id":"ask-multiple",
        "questions":[{"question":"What should we check?","header":"Window","multi_select":true,
        "options":[{"label":"Title bar"},{"label":"Corners"}]}]}
    }))
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn terminal_forms_start_empty_and_combine_multiple_choices_with_free_text() {
        let mut request = sample_multi().questions.unwrap();
        let mut q = request.questions[0].clone();
        q.multi = false;
        request.questions.push(q);
        let mut f = Form::new(&request);
        assert!(f.begin().is_none());
        f.choose(0, 1);
        f.choose(0, 0);
        f.answers[0].custom.as_mut().unwrap().text = "  缩放\n跨屏 ".into();
        assert!(!f.complete());
        f.choose(1, 0);
        assert!(f.complete());
        assert_eq!(
            f.replies()[0],
            Reply {
                selected: vec![0, 1],
                custom: Some("缩放 跨屏".into())
            }
        );
        f.choose(0, 0);
        assert_eq!(f.replies()[0].selected, [1]);
        f.answers[1].custom.as_mut().unwrap().text = "自定义".into();
        assert_eq!(f.replies()[1].selected, Vec::<usize>::new());
        f.choose(1, 1);
        assert_eq!(
            f.replies()[1],
            Reply {
                selected: vec![1],
                custom: None
            }
        );
        assert!(f.begin().is_some());
        assert!(f.begin().is_none());
    }
    #[test]
    fn typed_answers_override_the_chosen_option_until_cleared() {
        let req = sample(Uuid::new_v4(), false).questions.unwrap();
        let mut f = Form::new(&req);
        assert_eq!(f.values(), ["Title bar", "ok"]);
        f.choose(0, 1);
        let d = f.answers[0].custom.as_mut().unwrap();
        d.text = "  自定义  ".into();
        assert_eq!(f.values(), ["自定义", "ok"]);
        f.answers[0].custom.as_mut().unwrap().text = "  ".into();
        assert_eq!(f.begin().unwrap(), ["Corners", "ok"]);
        assert!(f.begin().is_none());
        f.choose(0, 0);
        assert_eq!(f.values(), ["Corners", "ok"]);
    }
    #[test]
    fn private_answers_are_forgotten_and_composition_is_never_sent() {
        let req = sample(Uuid::new_v4(), true).questions.unwrap();
        let mut f = Form::new(&req);
        f.focused = Some(1);
        let d = f.field_mut().unwrap();
        assert!(d.secret);
        d.line.commit(&mut d.text, None, "private", d.secret);
        assert!(!d.line.can_undo());
        d.line.mark(&d.text, None, "zhong", Some(5..5));
        assert!(f.begin().is_none());
        assert!(f.blur());
        f.clear_private();
        assert_eq!(f.values(), ["Title bar", "ok"]);
    }
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl Agents {
    pub(in crate::workspace_view) fn sample_multi_question(&mut self, cx: &mut Context<Self>) {
        self.set_thread_snapshot(sample_multi(), cx);
    }
    pub(in crate::workspace_view) fn picker_state(
        &self,
    ) -> Option<(bool, Vec<usize>, Option<String>)> {
        let f = self.current_form()?;
        let first = f.replies().into_iter().next()?;
        Some((f.complete(), first.selected, first.custom))
    }
    pub(in crate::workspace_view) fn sample_questions(
        &mut self,
        restore: bool,
        cx: &mut Context<Self>,
    ) {
        let key = self.selection.unwrap();
        let instance = if restore {
            self.forms[&key].request.instance
        } else {
            Uuid::new_v4()
        };
        self.set_thread_snapshot(sample(instance, false), cx);
        if !restore {
            self.forms.get_mut(&key).unwrap().captured = Some(vec![]);
        }
        self.sync(cx);
    }
    pub(in crate::workspace_view) fn question_state(&self) -> (Vec<String>, Option<usize>, usize) {
        let f = self.current_form().unwrap();
        (f.values(), f.focused, f.captured.as_ref().unwrap().len())
    }
    pub(in crate::workspace_view) fn check_questions(&mut self, ok: bool, cx: &mut Context<Self>) {
        let f = self.current_form().unwrap();
        let sent = f.captured.as_ref().unwrap();
        assert_eq!(sent.len(), if ok { 2 } else { 1 });
        let p = sent.last().unwrap();
        assert_eq!(p["request_id"], "17");
        assert_eq!(p["expected_request_instance"], f.instance.to_string());
        assert_eq!(
            p["answers"],
            serde_json::json!({"area":["Corners"],"note":["检查缩放"]})
        );
        self.finish_answers(self.selection.unwrap(), f.instance, ok, cx);
    }
}
