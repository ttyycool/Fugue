//! A terminal's activity carries its to-do list. The composer shows it
//! only when a live turn/plan checklist is not already taking its place.
use super::*;
use fugue_protocol::{BlockActivity, TodoItem, TodoList, TodoStatus};
use std::collections::HashMap;
mod history;

#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct List {
    owner: Uuid,
    turn: u64,
    data: TodoList,
}
fn label(item: &TodoItem) -> &str {
    if item.status == TodoStatus::InProgress {
        if let Some(active) = item
            .active_text
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            return active;
        }
    }
    &item.text
}
impl List {
    pub(super) fn read(owner: Uuid, a: &BlockActivity) -> Option<Self> {
        let data = a.todos.as_ref()?;
        if !data.items.iter().any(|i| i.status != TodoStatus::Cancelled) {
            return None;
        }
        Some(Self {
            owner,
            turn: a.turn,
            data: data.clone(),
        })
    }
    fn items(&self) -> impl Iterator<Item = &TodoItem> {
        self.data
            .items
            .iter()
            .filter(|i| i.status != TodoStatus::Cancelled)
    }
    fn finished(&self) -> bool {
        self.data.total > 0 && self.data.done >= self.data.total
    }
    pub(super) fn show_count(&self) -> bool {
        self.data.total > 0 && !self.finished()
    }
    fn visible(&self) -> bool {
        !self.finished() || self.turn <= self.data.turn
    }
    pub(super) fn progress(&self) -> String {
        format!("{}/{}", self.data.done, self.data.total)
    }
    fn fill(&self) -> f32 {
        if self.data.total == 0 || self.data.done == 0 {
            0.
        } else {
            (48. * self.data.done as f32 / self.data.total as f32).clamp(3., 48.)
        }
    }
    fn headline(&self) -> Option<&str> {
        self.data
            .current
            .as_deref()
            .filter(|s| !s.is_empty())
            .or_else(|| {
                self.items()
                    .find(|i| i.status == TodoStatus::InProgress)
                    .map(label)
            })
            .or_else(|| {
                self.items()
                    .find(|i| i.status == TodoStatus::Pending)
                    .map(label)
            })
    }
    fn expanded(&self, crowded: bool, manual: Option<bool>) -> bool {
        manual.unwrap_or_else(|| {
            !crowded && !self.finished() && self.turn <= self.data.turn && self.items().count() <= 5
        })
    }
}

// Call once per tab. A sibling's list retains its own block and turn
// so history requests never go to the active but unrelated pane.
pub(super) fn share_split_list<'a>(mut rows: impl Iterator<Item = &'a mut activity::Details>) {
    let mut missing = Vec::new();
    let Some(first) = rows.find_map(|r| match &r.todos {
        Some(list) => Some(list.clone()),
        None => {
            missing.push(r);
            None
        }
    }) else {
        return;
    };
    for r in missing.into_iter().chain(rows) {
        r.todos.get_or_insert_with(|| first.clone());
    }
}

#[derive(Default)]
pub(super) struct Cards {
    choices: HashMap<Key, bool>,
    pub(super) animation: Option<transition::Expansion>,
    scroll: ScrollHandle,
    history: Option<history::Popup>,
    history_button: std::rc::Rc<std::cell::Cell<Option<gpui::Bounds<Pixels>>>>,
}
impl Cards {
    pub(super) fn leave(&mut self) {
        self.animation = None;
        self.history = None;
        self.history_button.set(None);
        self.scroll = Default::default();
    }
    pub(super) fn dismiss_history(&mut self) {
        self.history = None;
    }
    pub(super) fn retain(&mut self, rows: &[Row]) {
        self.choices
            .retain(|key, _| rows.iter().any(|r| r.key == *key));
    }
    fn fraction(&self, expanded: bool, animate: bool) -> f32 {
        transition::Expansion::frame(self.animation, expanded, animate).0
    }
    fn toggle(&mut self, key: Key, expanded: bool, animate: bool) {
        self.history = None;
        self.animation = animate.then(|| transition::Expansion::start(self.fraction(expanded, true), 0.14));
        self.choices.insert(key, !expanded);
    }
}
fn green(dark: bool) -> Hsla {
    rgb(if dark { 0x34d399 } else { 0x16a34a }).into()
}

pub(super) fn small_checklist(ink: Hsla) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |b, _, w, _| {
            let pt = |x, y| b.origin + gpui::point(px(x), px(y));
            let mut path = gpui::PathBuilder::stroke(px(1.1));
            for y in [2., 7.] {
                path.move_to(pt(0.5, y));
                path.line_to(pt(1.75, y + 1.25));
                path.line_to(pt(4., y - 1.25));
                path.move_to(pt(5., y));
                path.line_to(pt(10.5, y));
            }
            if let Ok(p) = path.build() {
                w.paint_path(p, ink)
            }
        },
    )
    .w(px(11.))
    .h(px(9.))
}
fn mark(status: TodoStatus, ink: Hsla) -> impl IntoElement {
    div()
        .relative()
        .flex_shrink_0()
        .w(px(14.))
        .h(px(14.))
        .flex()
        .items_center()
        .justify_center()
        .child(tab_preview::todo_mark(status, ink))
        .when(status == TodoStatus::Cancelled, |s| {
            s.child(
                div()
                    .absolute()
                    .left(px(4.5))
                    .top(px(6.4))
                    .h(px(1.2))
                    .w(px(5.))
                    .bg(ink),
            )
        })
}
pub(super) fn chevron(f: f32, ink: Hsla) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |b, _, w, _| {
            let (sin, cos) = (std::f32::consts::FRAC_PI_2 * f).sin_cos();
            let pos = |x, y| b.center() + gpui::point(px(x * cos - y * sin), px(x * sin + y * cos));
            let mut path = gpui::PathBuilder::stroke(px(1.35));
            path.move_to(pos(-1.8, -3.4));
            path.line_to(pos(1.6, 0.));
            path.line_to(pos(-1.8, 3.4));
            if let Ok(path) = path.build() {
                w.paint_path(path, ink)
            }
        },
    )
    .size(px(14.))
}
fn item_row(item: &TodoItem, p: Palette, dark: bool) -> impl IntoElement {
    let done = item.status == TodoStatus::Completed;
    let working = item.status == TodoStatus::InProgress;
    let (ink, fg) = if done {
        (green(dark).opacity(0.75), p.tertiary())
    } else if working {
        (p.accent(), p.accent())
    } else {
        (p.tertiary().opacity(0.8), p.muted)
    };
    div()
        .flex()
        .flex_shrink_0()
        .items_center()
        .w_full()
        .h(px(15.))
        .gap(px(7.))
        .child(mark(item.status, ink))
        .child(
            div()
                .flex_1()
                .min_w_0()
                .truncate()
                .text_size(px(12.))
                .line_height(px(15.))
                .text_color(fg)
                .when(done, |s| s.line_through())
                .when(working, |s| s.font_weight(FontWeight::MEDIUM))
                .child(label(item).to_owned()),
        )
}
impl Agents {
    fn active_list(&self) -> Option<(&List, bool)> {
        let row = self.current()?;
        if self.pending_tab().is_some() || !self.thread.snapshot.steps.is_empty() {
            return None;
        }
        let list = row.details.todos.as_ref()?.as_ref();
        if !list.visible() {
            return None;
        }
        let crowded = self.thread.prompt_gate_visible() || self.thread.side_id.is_some();
        Some((
            list,
            list.expanded(crowded, self.todos.choices.get(&row.key).copied()),
        ))
    }
    fn toggle_todos(&mut self, key: Key, cx: &mut Context<Self>) {
        if self.selection != Some(key) {
            return;
        }
        let Some((_, expanded)) = self.active_list() else {
            return;
        };
        self.todos.toggle(
            key,
            expanded,
            self.motion != Motion::Off && !crate::config::reduce_motion(),
        );
        cx.notify()
    }
    pub(super) fn todo_card(
        &self,
        width: f32,
        p: Palette,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> (f32, Option<gpui::AnyElement>) {
        let Some((list, expanded)) = self.active_list() else {
            return (0., None);
        };
        let key = self.selection.unwrap();
        let zh = self.language.is_chinese();
        let dark = self.theme.dark;
        let completed = list.finished();
        let (f, running) = transition::Expansion::frame(
            self.todos.animation,
            expanded,
            self.motion != Motion::Off && !crate::config::reduce_motion(),
        );
        if running {
            w.request_animation_frame();
        }
        let ink = if completed { green(dark) } else { p.accent() };
        let title = match (zh, completed) {
            (true, false) => "待办",
            (true, true) => "全部完成",
            (false, true) => "All done",
            _ => "To-do",
        };
        let mut toggle = div()
            .id("todo-toggle")
            .min_w_0()
            .flex_1()
            .h_full()
            .flex()
            .items_center()
            .gap(px(7.))
            .cursor_pointer()
            .on_click(cx.listener(move |v, _, _, cx| v.toggle_todos(key, cx)))
            .child(if completed {
                mark(TodoStatus::Completed, ink).into_any_element()
            } else {
                plan::checklist_icon(ink).into_any_element()
            })
            .child(
                div()
                    .flex_shrink_0()
                    .text_size(px(11.5))
                    .text_color(p.ink)
                    .font_weight(FontWeight::SEMIBOLD)
                    .child(title),
            )
            .child(
                div()
                    .flex_shrink_0()
                    .font_family("Consolas")
                    .text_size(px(10.5))
                    .text_color(p.muted)
                    .font_weight(FontWeight::MEDIUM)
                    .child(list.progress()),
            )
            .child(
                div()
                    .w(px(48.))
                    .h(px(3.))
                    .flex_shrink_0()
                    .rounded_full()
                    .bg(p.ink.opacity(if dark { 0.14 } else { 0.08 }))
                    .child(div().w(px(list.fill())).h_full().rounded_full().bg(ink)),
            );
        if !completed && f < 1. {
            if let Some(text) = list.headline() {
                toggle = toggle.child(
                    div()
                        .ml(px(3.))
                        .min_w_0()
                        .flex_1()
                        .flex()
                        .items_center()
                        .gap(px(7.))
                        .opacity(1. - f)
                        .child(mark(TodoStatus::InProgress, p.accent()))
                        .child(
                            div()
                                .min_w_0()
                                .flex_1()
                                .truncate()
                                .text_size(px(11.5))
                                .text_color(p.muted)
                                .child(text.to_owned()),
                        ),
                );
            }
        }
        let header = div()
            .w_full()
            .flex()
            .flex_shrink_0()
            .items_center()
            .gap(px(7.))
            .h(px(17.))
            .line_height(px(16.))
            .child(toggle)
            .when(f > 0., |s| {
                let anchor = self.todos.history_button.clone();
                let open = self.todos.history.is_some();
                s.child(transition::layer(
                    div()
                        .id("todo-changes")
                        .relative()
                        .child(gpui::canvas(
                            |_, _, _| (),
                            move |bounds, _, w, _| {
                                if anchor.replace(Some(bounds)) != Some(bounds) && open {
                                    w.request_animation_frame();
                                }
                            },
                        ).absolute().inset_0())
                        .cursor_pointer()
                        .flex_shrink_0()
                        .text_color(p.tertiary())
                        .font_weight(FontWeight::MEDIUM)
                        .text_size(px(10.5))
                        .hover(move |s| s.text_color(p.accent()))
                        .opacity(f)
                        .child(if zh {
                            "查看变更记录"
                        } else {
                            "View history"
                        })
                        .on_click(cx.listener(move |v, _, _, cx| {
                            v.toggle_todo_history(key, cx);
                            cx.stop_propagation();
                        })),
                    expanded,
                ))
            })
            .child(
                div()
                    .id("todo-chevron")
                    .cursor_pointer()
                    .flex_shrink_0()
                    .child(chevron(f, p.tertiary()))
                    .on_click(cx.listener(move |v, _, _, cx| v.toggle_todos(key, cx))),
            );
        let count = list.items().count();
        let rows = if count > 10 {
            190.
        } else {
            count as f32 * 19. - 4.
        };
        let note = list
            .data
            .explanation
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty());
        let note_height = note.map_or(0., |text| 6. + line_count(text, width - 48., 11., w) * 15.);
        let height = 36. + (6. + rows + note_height) * f;
        let mut card = div()
            .w(px(width))
            .h(px(height))
            .mb(px(8.))
            .px(px(12.))
            .py(px(8.5))
            .flex()
            .flex_col()
            .overflow_hidden()
            .border_1()
            .border_color(p.card_border())
            .rounded(px(12.))
            .bg(p.card())
            .child(header);
        if f > 0. {
            let mut body = div()
                .id("todo-items")
                .mt(px(6.))
                .w_full()
                .flex()
                .flex_col()
                .gap(px(4.))
                .h(px(rows))
                .flex_shrink_0()
                .opacity(f)
                .when(count > 10, |s| {
                    s.overflow_y_scroll().track_scroll(&self.todos.scroll)
                });
            for task in list.items() {
                body = body.child(item_row(task, p, dark))
            }
            card = card.child(body).when(count > 10, |card| {
                card.child(Self::rail(&self.todos.scroll, RailAxis::Vertical, p, cx))
            });
            if let Some(text) = note {
                card = card.child(
                    div()
                        .mt(px(6.))
                        .ml(px(21.))
                        .text_size(px(11.))
                        .text_color(p.tertiary())
                        .line_height(px(15.))
                        .line_clamp(2)
                        .flex_shrink_0()
                        .opacity(f)
                        .child(text.to_owned()),
                )
            }
        }
        (height + 8., Some(card.into_any_element()))
    }
}

fn line_count(text: &str, width: f32, size: f32, w: &Window) -> f32 {
    let run = w.text_style().to_run(text.len());
    w.text_system()
        .shape_text(
            text.to_string().into(),
            px(size),
            &[run],
            Some(px(width.max(1.))),
            None,
        )
        .map(|lines| {
            lines
                .iter()
                .map(|l| 1 + l.wrap_boundaries.len())
                .sum::<usize>()
                .clamp(1, 2) as f32
        })
        .unwrap_or(1.)
}

#[cfg(test)]
mod tests {
    use super::*;
    fn sample(done: u32, total: u32) -> List {
        let a = BlockActivity {
            turn: 3,
            todos: Some(TodoList {
                source: fugue_protocol::TodoSource::ClaudeTasks,
                done,
                total,
                current: None,
                turn: 3,
                rev: 1,
                updated_ms: 0,
                explanation: None,
                items: (0..total)
                    .map(|i| TodoItem {
                        id: None,
                        text: format!("task {i}"),
                        active_text: Some(format!(" doing {i} ")),
                        status: if i < done {
                            TodoStatus::Completed
                        } else if i == done {
                            TodoStatus::InProgress
                        } else {
                            TodoStatus::Pending
                        },
                        since_ms: 0,
                    })
                    .collect(),
            }),
            ..BlockActivity::idle(0)
        };
        List::read(Uuid::new_v4(), &a).unwrap()
    }
    #[test]
    fn default_fold_rule_tracks_visible_rows_turn_gate_and_manual_override() {
        let mut l = sample(2, 6);
        assert!(!l.expanded(false, None));
        l.data.items[5].status = TodoStatus::Cancelled;
        l.data.total = 5;
        assert!(l.expanded(false, None));
        assert!(!l.expanded(true, None));
        assert!(l.expanded(true, Some(true)));
        assert!(!l.expanded(false, Some(false)));
        l.turn += 1;
        assert!(l.visible());
        assert!(!l.expanded(false, None));
        let mut done = sample(2, 2);
        assert!(done.visible() && !done.expanded(false, None) && !done.show_count());
        assert!(done.expanded(true, Some(true)));
        done.turn += 1;
        assert!(!done.visible());
    }
    #[test]
    fn hidden_cancelled_tasks_active_text_headline_and_progress_limits() {
        let mut l = sample(1, 100);
        assert_eq!(l.headline(), Some("doing 1"));
        assert_eq!(l.fill(), 3.);
        assert_eq!(l.progress(), "1/100");
        assert_eq!(label(&l.data.items[0]), "task 0");
        l.data.current = Some("Current".into());
        assert_eq!(l.headline(), Some("Current"));
        l.data.current = None;
        l.data.items[1].active_text = Some("   ".into());
        assert_eq!(l.headline(), Some("task 1"));
        l.data.items[1].status = TodoStatus::Cancelled;
        assert_eq!(l.headline(), Some("task 2"));
        l.data
            .items
            .iter_mut()
            .for_each(|t| t.status = TodoStatus::Cancelled);
        let mut a = BlockActivity::idle(0);
        assert!(List::read(l.owner, &a).is_none());
        a.todos = Some(l.data);
        assert!(List::read(l.owner, &a).is_none());
        assert_eq!(sample(0, 3).fill(), 0.);
        assert_eq!(sample(2, 2).fill(), 48.);
    }
    #[test]
    fn split_prefers_own_list_otherwise_uses_first_sibling_with_its_turn() {
        let first = Arc::new(sample(1, 3));
        let second = Arc::new(sample(2, 4));
        let mut rows = [
            activity::Details::default(),
            activity::Details::default(),
            activity::Details::default(),
            activity::Details::default(),
        ];
        rows[1].todos = Some(first.clone());
        rows[2].todos = Some(second.clone());
        share_split_list(rows.iter_mut());
        for (i, expected) in [first.owner, first.owner, second.owner, first.owner]
            .into_iter()
            .enumerate()
        {
            assert_eq!(rows[i].todos.as_ref().unwrap().owner, expected);
        }
    }
    #[test]
    fn manual_choice_stays_per_tab_and_motion_can_be_disabled() {
        let mut cards = Cards::default();
        let a = Key {
            host: None,
            pane: Uuid::new_v4(),
        };
        let b = Key {
            host: Some(Uuid::new_v4()),
            pane: a.pane,
        };
        cards.toggle(a, true, true);
        assert_eq!(cards.fraction(false, false), 0.);
        cards.leave();
        assert_eq!(cards.choices.get(&a), Some(&false));
        assert!(cards.choices.get(&b).is_none());
        cards.toggle(b, false, false);
        assert_eq!(cards.fraction(true, true), 1.);
        assert!(cards.animation.is_none());
    }
    #[test]
    fn idle_pane_still_publishes_todos_and_same_counts_update_text() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        let mut a = BlockActivity::idle(0);
        a.todos = Some(sample(1, 4).data);
        *pane.activity.lock().unwrap() = Some(a.clone());
        let (phase, old) = activity::report(&pane, false);
        assert!(phase.is_none() && old.todos.is_some());
        a.todos.as_mut().unwrap().items[1].active_text = Some("Updated".into());
        *pane.activity.lock().unwrap() = Some(a);
        let (_, new) = activity::report(&pane, false);
        assert_ne!(old.todos, new.todos);
    }
}
