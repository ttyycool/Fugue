//! History belongs to the terminal carrying the list, including in a split tab.
use super::*;
use fugue_protocol::{TodoChange, TodosResult};
use serde_json::{json, Value};

enum State {
    Loading(Instant),
    Loaded(Vec<Entry>),
    Failed(HistoryError),
}

enum HistoryError {
    Unavailable,
    InvalidReply,
    Request(String),
}

impl HistoryError {
    fn message(&self, zh: bool) -> String {
        let reason = match self {
            Self::Unavailable => if zh { "终端未连接" } else { "Terminal disconnected" },
            Self::InvalidReply => if zh { "服务端返回的记录无效" } else { "Invalid server response" },
            Self::Request(detail) => detail.lines().map(str::trim)
                .find(|s| !s.is_empty())
                .unwrap_or(if zh { "请求失败" } else { "Request failed" }),
        };
        if zh {
            format!("读不到变更记录，{reason}")
        } else {
            format!("Could not load history. {reason}")
        }
    }
}

struct Entry {
    at: String,
    change: TodoChange,
}
impl Entry {
    fn new(change: TodoChange) -> Self {
        let at = chrono::DateTime::from_timestamp_millis(change.at_ms)
            .map(|d| d.with_timezone(&chrono::Local).format("%H:%M").to_string())
            .unwrap_or_else(|| "--:--".into());
        Self { at, change }
    }
}
fn decode(data: Value, block: &str) -> Option<Vec<Entry>> {
    let reply: TodosResult = serde_json::from_value(data).ok()?;
    if reply.block_id != block {
        return None;
    }
    Some(reply.history.into_iter().rev().map(Entry::new).collect())
}
fn column_width(w: &Window, text: &str, mono: bool) -> f32 {
    let mut run = w.text_style().to_run(text.len());
    if mono {
        run.font.family = "Consolas".into();
    } else {
        run.font.weight = FontWeight::MEDIUM;
    }
    let size = px(if mono { 10.5 } else { 11. });
    w.text_system().shape_line(text.to_owned().into(), size, &[run], None).width.into()
}

fn summary(change: &TodoChange, zh: bool) -> &'static str {
    use TodoStatus::*;
    let pair = match (change.from, change.to) {
        (None, Some(_)) => ["Added", "新增"],
        (_, None) => ["Removed", "移除"],
        (_, Some(Completed)) => ["Done", "完成"],
        (_, Some(InProgress)) => ["Started", "开始"],
        (_, Some(Cancelled)) => ["Cancelled", "取消"],
        (_, Some(Pending)) => ["Reopened", "重新打开"],
    };
    pair[usize::from(zh)]
}
pub(super) struct Popup {
    id: Uuid,
    owner: Key,
    pane: Weak<TerminalPane>,
    state: State,
    scroll: ScrollHandle,
}
struct Placement {
    left: f32,
    top: f32,
    height: f32,
    tip: f32,
    above: bool,
}

fn place(x: f32, y: f32, needed: f32, width: f32, height: f32) -> Placement {
    let left = (x - 170.).clamp(8., (width - 348.).max(8.));
    let desired = 50. + needed.min(260.);
    // Eight points of label, ten for the tip, eight at the window edge.
    let upper = y - 26.;
    let lower = height - y - 26.;
    let above = upper >= desired || upper >= lower;
    let height = desired.min((if above { upper } else { lower }).max(66.));
    let top = if above { y - 18. - height } else { y + 18. };
    // Keep the 28-point arrow base on the flat edge between 12-point corners.
    let inset = 12. + 28. / 2.;
    Placement { left, top, height, above, tip: (x - left).clamp(inset, 340. - inset) }
}

fn tip(at: f32, above: bool, fill: Hsla, border: Hsla) -> impl IntoElement {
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

impl Agents {
    fn list_owner(&self) -> Option<(Key, Arc<TerminalPane>)> {
        let (list, true) = self.active_list()? else {
            return None;
        };
        let active = self.current()?;
        let owner = self.rows.iter().find(|r| {
            r.key.pane == list.owner
                && r.tab == active.tab
                && r.session == active.session
                && r.key.host == active.key.host
        })?;
        Some((owner.key, owner.pane.upgrade()?))
    }
    fn valid_popup(&self) -> Option<&Popup> {
        let history = self.todos.history.as_ref()?;
        let (key, pane) = self.list_owner()?;
        (key == history.owner && history.pane.ptr_eq(&Arc::downgrade(&pane))).then_some(history)
    }
    pub(in crate::workspace_view::deck) fn todo_key(
        &mut self,
        e: &KeyDownEvent,
        cx: &mut Context<Self>,
    ) -> bool {
        let Some(popup) = self.valid_popup() else { return false };
        let k = &e.keystroke;
        let key = k.key.as_str();
        match key {
            "escape" => self.todos.dismiss_history(),
            "home" => popup.scroll.set_offset(Default::default()),
            "end" => popup.scroll.scroll_to_bottom(),
            "up" | "down" | "pageup" | "pagedown" => {
                let mut position = popup.scroll.offset();
                let step = if key.starts_with("page") {
                    popup.scroll.bounds().size.height * 0.9
                } else {
                    px(21.)
                };
                let delta = if key.ends_with("up") { step } else { -step };
                position.y = (position.y + delta).clamp(-popup.scroll.max_offset().height, px(0.));
                popup.scroll.set_offset(position);
            }
            _ => {
                self.todos.dismiss_history();
                cx.notify();
                return false;
            }
        }
        cx.notify();
        cx.stop_propagation();
        true
    }
    pub(super) fn toggle_todo_history(&mut self, key: Key, cx: &mut Context<Self>) {
        if self.selection != Some(key) {
            return;
        }
        if self.todos.history.take().is_some() {
            cx.notify();
            return;
        }
        let Some((owner, pane)) = self.list_owner() else {
            return;
        };
        let id = Uuid::new_v4();
        let client = pane.agent_client().filter(|c| c.host_id == owner.host);
        self.todos.history = Some(Popup {
            id,
            owner,
            pane: Arc::downgrade(&pane),
            state: State::Loading(Instant::now()),
            scroll: Default::default(),
        });
        cx.notify();
        let target = client.zip(pane.block_id.clone());
        let worker = crate::remote::runtime().spawn(async move {
            let (client, block) = target.ok_or(HistoryError::Unavailable)?;
            let data = client
                .call_rpc_async("block.todos", json!({"block_id":block}))
                .await
                .map_err(|error| HistoryError::Request(error.to_string()))?;
            decode(data, &block).ok_or(HistoryError::InvalidReply)
        });
        cx.spawn(async move |weak, cx| {
            let result = worker.await.unwrap_or(Err(HistoryError::Unavailable));
            let _ = weak.update(cx, |v, cx| {
                if let Some(popup) = v.todos.history.as_mut().filter(|h| h.id == id) {
                    popup.state = result.map_or_else(State::Failed, State::Loaded);
                    cx.notify()
                }
            });
        })
        .detach()
    }
    pub(in crate::workspace_view::deck) fn todo_history(
        &mut self,
        p: Palette,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<gpui::AnyElement> {
        if self.todos.history.is_none() {
            return None;
        }
        let Some(popup) = self.valid_popup() else {
            self.todos.history = None;
            return None;
        };
        let dark = self.theme.dark;
        let zh = self.language.is_chinese();
        let mut body = div()
            .id("todo-history-rows")
            .flex()
            .flex_col()
            .gap(px(5.))
            .w_full()
            .min_h_0()
            .overflow_y_scroll()
            .track_scroll(&popup.scroll)
            .text_color(p.tertiary())
            .text_size(px(11.5))
            .line_height(px(16.));
        let mut needed = 16.;
        match &popup.state {
            State::Loading(start) => {
                let animate = self.motion != Motion::Off
                    && !crate::config::reduce_motion()
                    && w.is_window_active();
                let phase = if animate {
                    w.request_animation_frame();
                    start.elapsed().as_secs_f32().fract()
                } else {
                    0.
                };
                body = body.child(
                    div()
                        .flex()
                        .items_center()
                        .gap(px(6.))
                        .child(plan::arc(11., 1.4, p.tertiary(), phase, 0.72))
                        .child(if zh { "读取中…" } else { "Loading…" }),
                )
            }
            State::Failed(error) => {
                let message = error.message(zh);
                needed = 16. * line_count(&message, 314., 11.5, w);
                body = body.child(div().w_full().flex_shrink_0().line_clamp(2).child(message));
            }
            State::Loaded(items) if items.is_empty() => {
                body = body.child(if zh {
                    "这次会话里还没有变更"
                } else {
                    "No changes in this session yet"
                })
            }
            State::Loaded(items) => {
                // The action varies from “Done” to “Reopened”. Measure the
                // remaining column instead of guessing by language.
                let available = 314. - 3. * 7. - 12. - column_width(w, "00:00", true);
                needed = 0.;
                for item in items {
                    let change = &item.change;
                    let status = change.to.unwrap_or(TodoStatus::Cancelled);
                    let color = match status {
                        TodoStatus::Completed => green(dark),
                        TodoStatus::InProgress => p.accent(),
                        _ => p.tertiary(),
                    };
                    let action = summary(change, zh);
                    if needed < 260. {
                        let width = available - column_width(w, action, false);
                        needed += if needed > 0. { 5. } else { 0. };
                        needed += 16. * line_count(&change.text, width, 11.5, w);
                    }
                    body = body.child(
                        div()
                            .flex()
                            .flex_shrink_0()
                            .items_start()
                            .w_full()
                            .gap(px(7.))
                            .child(
                                div()
                                    .font_family("Consolas")
                                    .text_size(px(10.5))
                                    .flex_shrink_0()
                                    .child(item.at.clone()),
                            )
                            .child(
                                div().w(px(12.)).h(px(16.)).flex_shrink_0()
                                    .flex().items_center().justify_center()
                                    .child(mark(status, color)),
                            )
                            .child(
                                div()
                                    .flex_shrink_0()
                                    .text_size(px(11.))
                                    .text_color(p.muted)
                                    .font_weight(FontWeight::MEDIUM)
                                    .child(action),
                            )
                            .child(
                                div()
                                    .min_w_0()
                                    .flex_1()
                                    .line_clamp(2)
                                    .text_color(p.ink)
                                    .child(change.text.clone()),
                            ),
                    )
                }
            }
        }
        let anchor = self.todos.history_button.get()?.center();
        let pos = place(
            f32::from(anchor.x), f32::from(anchor.y), needed,
            f32::from(w.viewport_size().width), f32::from(w.viewport_size().height),
        );
        let border = p.card_border();
        let card = div()
            .id("agents-todo-history")
            .absolute()
            .occlude()
            .top(px(pos.top))
            .left(px(pos.left))
            .w(px(340.))
            .h(px(pos.height))
            .flex()
            .flex_col()
            .gap(px(8.))
            .p(px(12.))
            .rounded(px(12.))
            .bg(p.raised())
            .border_1()
            .border_color(border)
            .shadow_lg()
            .child(tip(pos.tip, pos.above, p.raised(), border))
            .child(
                div()
                    .flex_shrink_0()
                    .text_color(p.ink)
                    .text_size(px(12.))
                    .line_height(px(16.))
                    .font_weight(FontWeight::SEMIBOLD)
                    .child(if zh {
                        "待办变更记录"
                    } else {
                        "To-do history"
                    }),
            )
            .child(body)
            .on_mouse_down_out(cx.listener(|v, e: &MouseDownEvent, _, cx| {
                // The trigger handles its own click. Dismissing on mouse down
                // there would reopen the popover and send a second request.
                if !v.todos.history_button.get().is_some_and(|b| b.contains(&e.position)) {
                    v.todos.dismiss_history();
                    cx.notify();
                }
            }));
        Some(card.into_any_element())
    }
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn todo_state(&self) -> Option<(bool, usize, Option<i32>)> {
        let (list, expanded) = self.active_list()?;
        let history = self.valid_popup().map(|h| match &h.state {
            State::Loading(_) => -1,
            State::Loaded(rows) => rows.len() as i32,
            State::Failed(_) => -2,
        });
        Some((expanded, list.items().count(), history))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn history_follows_its_button_and_fits_on_the_available_side() {
        let up = place(1145., 590., 450., 1380., 860.);
        assert!(up.above);
        assert_eq!((up.left, up.top, up.height, up.tip), (975., 262., 310., 170.));
        let down = place(920., 140., 300., 960., 620.);
        assert!(!down.above);
        assert_eq!(down.left + down.tip, 920.);
        assert!(down.top + down.height <= 612.);
        let right = place(930., 140., 300., 960., 620.);
        assert_eq!(right.left + 340., 952.);
        assert_eq!(right.tip + 14., 340. - 12.);
        let tight = place(12., 310., 390., 960., 620.);
        assert!(tight.above);
        assert_eq!((tight.left, tight.top, tight.height, tight.tip), (8., 8., 284., 26.));
    }

    #[test]
    fn history_errors_distinguish_transport_from_the_wrong_block() {
        let message = HistoryError::Request("  unavailable\nextra context".into());
        assert_eq!(message.message(false), "Could not load history. unavailable");
        assert_ne!(HistoryError::Unavailable.message(true), HistoryError::InvalidReply.message(true));
        assert!(HistoryError::Request(String::new()).message(true).ends_with("请求失败"));
    }

    #[test]
    fn history_is_newest_first_and_only_from_the_requested_block() {
        let data = json!({"block_id":"a","supported":true,"history":[
            {"text":"A","to":"pending","at_ms":1000,"turn":1},
            {"text":"A","from":"pending","to":"in_progress","at_ms":2000,"turn":1},
            {"text":"A","from":"in_progress","to":"completed","at_ms":3000,"turn":1},
            {"text":"A","from":"completed","to":"pending","at_ms":4000,"turn":1},
            {"text":"A","from":"pending","to":"cancelled","at_ms":5000,"turn":1},
            {"text":"A","from":"cancelled","at_ms":6000,"turn":1}
        ]});
        assert!(decode(data.clone(), "b").is_none());
        assert!(decode(json!({"history":[]}), "a").is_none());
        let entries = decode(data, "a").unwrap();
        assert!(entries.iter().all(|r| r.at.len() == 5));
        assert_eq!(
            entries
                .iter()
                .map(|r| summary(&r.change, true))
                .collect::<Vec<_>>(),
            ["移除", "取消", "重新打开", "完成", "开始", "新增"]
        );
        assert!(decode(json!({"block_id":"a","supported":false}), "a")
            .unwrap()
            .is_empty());
    }
}
