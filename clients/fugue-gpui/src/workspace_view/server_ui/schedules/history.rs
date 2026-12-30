//! A single schedule dialog owns its polling task. Dropping the dialog cancels
//! the timer, and the instance id rejects responses for a reopened task.
use super::presentation::{outcome, timestamp, ScheduleTone};
use super::*;
use gpui::{HighlightStyle, StyledText, TextLayout};
use unicode_segmentation::UnicodeSegmentation;
use uuid::Uuid;

const LIMIT: usize = 30;
const INTERVAL: Duration = Duration::from_secs(3);

#[derive(Clone, Debug, PartialEq, Eq)]
struct Record {
    id: String,
    number: Option<i64>,
    manual: bool,
    start: String,
    complete: Option<String>,
    outcome: String,
    detail: String,
}
fn records(id: &str, values: &[Value], scoped: bool) -> Vec<Record> {
    values
        .iter()
        .filter_map(|r| {
            let val =
                |key: &str, alt: &str| r[key].as_str().or_else(|| r[alt].as_str()).unwrap_or("");
            let task = val("taskID", "task_id");
            if task != id && !(scoped && task.is_empty()) {
                return None;
            }
            let start = val("startedAt", "started_at");
            let number = r["runNumber"].as_i64().or_else(|| r["run_number"].as_i64());
            let key = r["id"]
                .as_str()
                .filter(|s| !s.is_empty())
                .map(str::to_owned)
                .unwrap_or_else(|| format!("{start}-{number:?}"));
            Some(Record {
                id: key,
                number,
                manual: val("triggerKind", "trigger_kind") == "manual",
                start: timestamp(start).unwrap_or_default(),
                complete: timestamp(val("completedAt", "completed_at")),
                outcome: string(r, "outcome").into(),
                detail: string(r, "detail").into(),
            })
        })
        .take(LIMIT)
        .collect()
}

pub(super) struct DetailSelection {
    row: usize,
    anchor: usize,
    head: usize,
    drag: Option<LabelDrag>,
}
impl DetailSelection {
    fn range(&self) -> std::ops::Range<usize> {
        self.anchor.min(self.head)..self.anchor.max(self.head)
    }
}

// A double click establishes a whole-word anchor. Keep both original edges
// so dragging through the anchor and back does not shrink it to one letter.
enum DragUnit {
    Character,
    Word(std::ops::Range<usize>),
    All,
}

pub(super) struct LabelDrag {
    layout: TextLayout,
    unit: DragUnit,
}

fn word_at(text: &str, at: usize) -> std::ops::Range<usize> {
    text.split_word_bound_indices()
        .find(|(start, word)| *start + word.len() > at)
        .map_or(at..at, |(start, word)| start..start + word.len())
}

impl DragUnit {
    fn endpoints(&self, text: &str, anchor: usize, pos: usize) -> (usize, usize) {
        match self {
            Self::Character => (anchor, pos),
            Self::All => (0, text.len()),
            Self::Word(range) if pos < range.start => (range.end, word_at(text, pos).start),
            Self::Word(range) if pos >= range.end => (range.start, word_at(text, pos).end),
            Self::Word(range) => (range.start, range.end),
        }
    }
}

impl LabelDrag {
    pub(super) fn begin(
        layout: &TextLayout, text: &str, e: &MouseDownEvent, previous: Option<usize>,
    ) -> (Self, usize, usize) {
        let pos = Self::hit(layout, text, e.position);
        let unit = if e.click_count >= 3 {
            DragUnit::All
        } else if e.click_count == 2 {
            DragUnit::Word(word_at(text, pos))
        } else {
            DragUnit::Character
        };
        let anchor = if e.modifiers.shift { previous.unwrap_or(pos) } else { pos };
        let (anchor, head) = unit.endpoints(text, anchor, pos);
        (Self { layout: layout.clone(), unit }, anchor, head)
    }

    pub(super) fn extend(
        &self, text: &str, p: gpui::Point<gpui::Pixels>, anchor: &mut usize, head: &mut usize,
    ) -> bool {
        let next = self.unit.endpoints(text, *anchor, Self::hit(&self.layout, text, p));
        if next == (*anchor, *head) {
            return false;
        }
        (*anchor, *head) = next;
        true
    }

    fn hit(layout: &TextLayout, text: &str, p: gpui::Point<gpui::Pixels>) -> usize {
        let offset = layout
            .index_for_position(p)
            .unwrap_or_else(|i| i)
            .min(text.len());
        if offset == text.len() {
            return offset;
        }
        text.grapheme_indices(true)
            .take_while(|(i, _)| *i <= offset)
            .last()
            .map_or(0, |(i, _)| i)
    }
}

pub(in crate::workspace_view::server_ui) struct Dialog {
    instance: Uuid,
    id: String,
    name: String,
    deleting: bool,
    confirm: bool,
    closing: bool,
    progress: f32,
    transition: Option<(Instant, f32)>,
    rows: Vec<Record>,
    scroll: gpui::ScrollHandle,
    indicator: scroll::Indicator,
    selection: Option<DetailSelection>,
    poll: Option<gpui::Task<()>>,
}
impl Dialog {
    fn new(schedule: &Schedule, id: String, deleting: bool) -> Option<Self> {
        let task = schedule.tasks.iter().find(|t| t["id"] == id)?;
        let rows = if deleting {
            vec![]
        } else {
            records(&id, &schedule.runs, false)
        };
        Some(Self {
            instance: Uuid::new_v4(),
            id,
            name: string(task, "name").trim().into(),
            deleting,
            confirm: false,
            closing: false,
            progress: 0.,
            transition: Some((Instant::now(), 0.)),
            rows,
            scroll: Default::default(),
            indicator: Default::default(),
            selection: None,
            poll: None,
        })
    }
    pub(in crate::workspace_view::server_ui) fn is_delete_alert(&self) -> bool {
        self.deleting
    }
    pub(in crate::workspace_view::server_ui) fn delete_id(&self) -> Option<&str> {
        (self.deleting && !self.closing).then_some(&self.id)
    }
    pub(in crate::workspace_view::server_ui) fn close(&mut self) {
        if self.closing {
            return;
        }
        self.indicator.cancel();
        self.closing = true;
        self.poll = None;
        self.transition = Some((Instant::now(), self.progress));
    }
    fn accept(&mut self, instance: Uuid, reply: Option<&Value>) -> bool {
        if self.closing || self.deleting || instance != self.instance {
            return false;
        }
        let Some(data) = reply.and_then(|v| v["runs"].as_array()) else {
            return false;
        };
        let rows = records(&self.id, data, true);
        if self.rows == rows {
            return false;
        }
        if let Some(sel) = self.selection.take() {
            if let Some(prev) = self.rows.get(sel.row) {
                if let Some(row) = rows
                    .iter()
                    .position(|r| r.id == prev.id && r.detail == prev.detail)
                {
                    self.selection = Some(DetailSelection {
                        row,
                        drag: None,
                        ..sel
                    });
                }
            }
        }
        // A changed card can alter both the thumb length and the scroll range.
        self.indicator.cancel();
        self.rows = rows;
        true
    }
}

impl State {
    pub(in crate::workspace_view::server_ui) fn animate_dialog(
        &mut self,
        window: &Window,
        now: Instant,
        animate: bool,
        cx: &mut Context<FugueWorkspace>,
    ) {
        let Some(d) = self.dialog.as_mut() else {
            return;
        };
        if !d.deleting && !d.closing {
            d.indicator.advance(&d.scroll, window, now, animate, cx);
        }
        if integrations::disclosure(
            &mut d.transition,
            &mut d.progress,
            !d.closing,
            160,
            now,
            animate,
        ) {
            window.request_animation_frame();
        }
        if d.closing && d.transition.is_none() {
            self.dialog = None;
        }
    }
}

async fn read_runs(client: Option<std::sync::Arc<FugueClient>>, id: String) -> Option<Value> {
    crate::remote::runtime()
        .spawn(async move {
            let mut temporary = None;
            let conn = if let Some(c) = client.filter(|c| c.is_connected()) {
                c
            } else {
                let (c, events) = tokio::task::spawn_blocking(FugueClient::connect_local)
                    .await
                    .ok()?
                    .ok()?;
                temporary = Some(events);
                c
            };
            let answer = conn
                .call_rpc_async(
                    "feishu.schedule.cli",
                    json!({"subcommand":"schedule.runs","args":{"id":id,"limit":LIMIT}}),
                )
                .await
                .ok();
            if temporary.is_some() {
                conn.disconnect();
            }
            answer
        })
        .await
        .ok()
        .flatten()
}

impl FugueWorkspace {
    pub(in crate::workspace_view::server_ui) fn show_schedule_dialog(
        &mut self,
        id: String,
        deleting: bool,
        cx: &mut Context<Self>,
    ) {
        let s = &mut self.services;
        let Some(schedule) = s.report.as_ref().and_then(|r| r.schedule.as_ref().ok()) else {
            return;
        };
        let Some(mut dialog) = Dialog::new(schedule, id.clone(), deleting) else {
            return;
        };
        self.search.blur();
        if !deleting {
            let instance = dialog.instance;
            let client = self.local_server.clone();
            #[cfg(feature = "visual-tests")]
            let fixture = std::env::var_os("FUGUE_GPUI_DEV_DIR").is_some();
            #[cfg(not(feature = "visual-tests"))]
            let fixture = false;
            let mut count = 0;
            dialog.poll=Some(cx.spawn(async move|weak,cx|{
                loop{
                    count+=1;
                    let reply=if fixture {
                        if id=="history-live" && count>1 {
                            Some(json!({"runs":[{"id":"latest","outcome":"completed","run_number":7,"trigger_kind":"manual",
                                "started_at":"2026-10-15T02:00:00Z","detail":"Latest run completed."}]}))
                        }else{None}
                    }else{
                        read_runs(client.clone(),id.clone()).await
                    };
                    let open=weak.update(cx,|v,cx|{
                        let Some(d)=v.services.dialog.as_mut().filter(|d|d.instance==instance && !d.closing) else{return false};
                        if d.accept(instance,reply.as_ref()){cx.notify();}
                        true
                    });
                    if !matches!(open,Ok(true)){break}
                    cx.background_executor().timer(INTERVAL).await;
                }
            }));
        }
        s.dialog = Some(dialog);
        cx.notify();
    }

    pub(in crate::workspace_view::server_ui) fn schedule_dialog_key(
        &mut self,
        key: &gpui::Keystroke,
        cx: &mut Context<Self>,
    ) {
        let Some(d) = self.services.dialog.as_mut().filter(|d| !d.closing) else {
            return;
        };
        match key.key.as_str() {
            "escape" => d.close(),
            "tab" | "left" | "right" if d.deleting => d.confirm = !d.confirm,
            "enter" | "space" if d.deleting && d.confirm => {
                self.service_action(Action::ConfirmDelete, cx);
                return;
            }
            "enter" | "space" if d.deleting => d.close(),
            "a" | "c" if key.modifiers.control => {
                if let Some(sel) = &mut d.selection {
                    let text = &d.rows[sel.row].detail;
                    if key.key == "a" {
                        sel.drag = None;
                        sel.anchor = 0;
                        sel.head = text.len();
                    } else if !sel.range().is_empty() {
                        cx.write_to_clipboard(ClipboardItem::new_string(text[sel.range()].into()));
                    }
                }
            }
            "home" | "end" | "up" | "down" | "pageup" | "pagedown" if !d.deleting => {
                d.indicator.cancel();
                let mut offset = d.scroll.offset();
                let page = d.scroll.bounds().size.height;
                offset.y = match key.key.as_str() {
                    "home" => px(0.),
                    "end" => -d.scroll.max_offset().height,
                    "up" => offset.y + px(26.),
                    "down" => offset.y - px(26.),
                    "pageup" => offset.y + page,
                    _ => offset.y - page,
                }
                .clamp(-d.scroll.max_offset().height, px(0.));
                d.scroll.set_offset(offset);
            }
            _ => return,
        }
        cx.notify();
    }
    fn run_row(&self, d: &Dialog, i: usize, r: &Record, cx: &Context<Self>) -> gpui::Div {
        let t = self.theme();
        let (label, tone) = outcome(&r.outcome);
        let mut card = div()
            .p(px(9.))
            .w_full()
            .rounded(px(8.))
            .border_1()
            .border_color(t.fg_alpha(0.07))
            .bg(t.fg_alpha(0.03))
            .flex()
            .flex_col()
            .gap(px(3.))
            .text_size(px(10.5))
            .line_height(px(14.))
            .text_color(t.secondary)
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(6.))
                    .child(
                        self.task_badge(label, tone)
                            .text_size(px(10.5))
                            .font_weight(FontWeight::SEMIBOLD),
                    )
                    .when_some(r.number, |v, n| {
                        v.child(div().font_family("Consolas").child(format!("#{n}")))
                    })
                    .child(self.tr(if r.manual { "Manual" } else { "Scheduled" }))
                    .child(div().flex_1())
                    .child(div().font_family("Consolas").child(r.start.clone())),
            )
            .when_some(r.complete.as_ref(), |v, time| {
                v.child(self.tr("Completed at %@").replace("%@", time))
            });
        if !r.detail.is_empty() {
            let selected = d
                .selection
                .as_ref()
                .filter(|s| s.row == i)
                .map(DetailSelection::range)
                .filter(|r| !r.is_empty());
            let text = StyledText::new(r.detail.clone()).with_highlights(selected.map(|range| {
                (
                    range,
                    HighlightStyle {
                        background_color: Some(t.accent_solid.opacity(0.28)),
                        ..Default::default()
                    },
                )
            }));
            let layout = text.layout().clone();
            card = card.child(
                div()
                    .id(("run-text", i))
                    .w_full()
                    .text_size(px(11.))
                    .text_color(t.foreground.opacity(0.85))
                    .cursor_text()
                    .child(text)
                    .on_mouse_down(
                        MouseButton::Left,
                        cx.listener(move |v, e: &MouseDownEvent, _, cx| {
                            let Some(d) = &mut v.services.dialog else {
                                return;
                            };
                            let Some(row) = d.rows.get(i) else { return };
                            let previous = d.selection.as_ref().filter(|s| s.row == i).map(|s| s.anchor);
                            let (drag, anchor, head) = LabelDrag::begin(&layout, &row.detail, e, previous);
                            d.selection = Some(DetailSelection {
                                row: i,
                                anchor,
                                head,
                                drag: Some(drag),
                            });
                            cx.stop_propagation();
                            cx.notify();
                        }),
                    ),
            );
        }
        card
    }

    fn history_card(&self, d: &Dialog, cx: &mut Context<Self>) -> gpui::Div {
        let t = self.theme();
        let heading = div()
            .flex_shrink_0()
            .flex()
            .items_center()
            .gap(px(10.))
            .px(px(18.))
            .py(px(12.))
            .border_b_1()
            .border_color(t.fg_alpha(0.12))
            .child(hosts::symbol(
                "M3 3V8H8 M3 8A7.6 7.6 0 1 1 4 15 M10 5V10L14 12",
                self.settings_tint(&t),
                20.,
            ))
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .flex()
                    .flex_col()
                    .gap(px(2.))
                    .child(
                        div()
                            .text_size(px(14.))
                            .font_weight(FontWeight::SEMIBOLD)
                            .child(self.tr("Schedule Run History")),
                    )
                    .child(
                        self.detail(format!(
                            "{} ({})",
                            d.name,
                            d.id.chars().take(8).collect::<String>()
                        ))
                        .truncate()
                        .text_size(px(11.5)),
                    ),
            )
            .child(
                self.detail(d.rows.len().to_string())
                    .font_family("Consolas"),
            );
        let body = div()
            .id("schedule-history")
            .size_full()
            .overflow_y_scroll()
            .track_scroll(&d.scroll)
            .when(d.rows.is_empty(), |v| {
                v.flex().items_center().justify_center().child(
                    self.detail(self.tr("No scheduled task runs recorded yet."))
                        .text_size(px(12.)),
                )
            })
            .when(!d.rows.is_empty(), |v| {
                v.child(
                    div().p(px(16.)).flex().flex_col().gap(px(8.)).children(
                        d.rows
                            .iter()
                            .enumerate()
                            .map(|(i, r)| self.run_row(d, i, r, cx)),
                    ),
                )
            });
        div()
            .w(px(520.))
            .max_w_full()
            .h(px(460.))
            .max_h_full()
            .flex()
            .flex_col()
            .child(heading)
            .child(
                div().relative().flex_1().min_h_0().w_full().overflow_hidden()
                    .child(body)
                    .children(d.indicator.render(&d.scroll, t.foreground)),
            )
            .child(
                div()
                    .flex_shrink_0()
                    .flex()
                    .justify_end()
                    .px(px(18.))
                    .py(px(12.))
                    .border_t_1()
                    .border_color(t.fg_alpha(0.12))
                    .child(
                        self.button("history-close", "Close", Action::Cancel, false, cx),
                    ),
            )
    }
    fn delete_card(&self, d: &Dialog, cx: &mut Context<Self>) -> gpui::Div {
        let t = self.theme();
        let title = self.tr("Delete scheduled task “%@”?").replace(
            "%@",
            if d.name.is_empty() {
                self.tr("Untitled Task")
            } else {
                &d.name
            },
        );
        div().w(px(292.)).max_w_full().p(px(20.)).flex().flex_col().items_center().gap(px(10.)).text_center()
            .child(schedule_icon(48.))
            .child(div().w(px(202.)).max_w_full().line_clamp(4).line_height(px(17.)).text_size(px(13.)).font_weight(FontWeight::SEMIBOLD).child(title))
            .child(self.detail(self.tr(super::DELETE_MESSAGE)).w_full().text_size(px(12.)))
            .child(self.button("confirm-delete","Delete",Action::ConfirmDelete,false,cx).w_full().h(px(30.)).mt(px(6.))
                .text_color(ScheduleTone::Critical.color(t)).when(d.confirm,|v|v.border_2().border_color(t.accent_solid)))
            .child(self.button("cancel-delete","Cancel",Action::Cancel,false,cx).w_full().h(px(30.))
                .when(!d.confirm,|v|v.border_2().border_color(t.accent_solid)))
    }
    pub(super) fn schedule_overlay(&self, cx: &mut Context<Self>) -> Option<gpui::AnyElement> {
        let d = self.services.dialog.as_ref()?;
        if d.closing {
            self.switches.pressed.cancel();
        }
        let t = self.theme();
        let card = if d.deleting {
            self.delete_card(d, cx)
        } else {
            self.history_card(d, cx)
        };
        Some(
            div()
                .absolute()
                .inset_0()
                .occlude()
                .p(px(12.))
                .flex()
                .items_center()
                .justify_center()
                .bg(gpui::black().opacity(0.24 * d.progress))
                .on_mouse_down(
                    MouseButton::Left,
                    cx.listener(|v, e: &MouseDownEvent, w, cx| {
                        if let Some(d) = &mut v.services.dialog {
                            if d.closing { return; }
                            if !d.deleting && d.indicator.down(&d.scroll, e.position, w, cx) {
                                if let Some(sel) = &mut d.selection { sel.drag = None; }
                                cx.stop_propagation();
                                cx.notify();
                            } else if d.selection.take().is_some() {
                                cx.notify();
                            }
                        }
                    }),
                )
                .on_mouse_move(cx.listener(|v, e: &MouseMoveEvent, _, cx| {
                    let Some(d) = &mut v.services.dialog else {
                        return;
                    };
                    if d.closing || d.deleting { return; }
                    if e.pressed_button != Some(MouseButton::Left) {
                        d.indicator.cancel();
                    }
                    if d.indicator.pointer(&d.scroll, e.position, false) {
                        cx.notify();
                    }
                    let Some(sel) = &mut d.selection else { return };
                    if e.pressed_button != Some(MouseButton::Left) {
                        sel.drag = None;
                        return;
                    }
                    if let Some(drag) = &sel.drag {
                        if drag.extend(&d.rows[sel.row].detail, e.position, &mut sel.anchor, &mut sel.head) {
                            cx.notify();
                        }
                    }
                }))
                .on_mouse_up(
                    MouseButton::Left,
                    cx.listener(|v, e: &gpui::MouseUpEvent, _, cx| {
                        let Some(d) = &mut v.services.dialog else { return };
                        if d.closing || d.deleting { return; }
                        if d.indicator.pointer(&d.scroll, e.position, true) {
                            cx.notify();
                        }
                        let Some(sel) = &mut d.selection else { return };
                        if let Some(drag) = sel.drag.take() {
                            if drag.extend(&d.rows[sel.row].detail, e.position, &mut sel.anchor, &mut sel.head) {
                                cx.notify();
                            }
                        }
                    }),
                )
                .on_mouse_up_out(MouseButton::Left, cx.listener(|v, e: &gpui::MouseUpEvent, _, cx| {
                    let Some(d) = &mut v.services.dialog else { return };
                    if !d.closing && d.indicator.held() {
                        d.indicator.pointer(&d.scroll, e.position, true);
                        cx.notify();
                    }
                }))
                .child(
                    card.relative()
                        .bottom(px(18. * (1. - d.progress)))
                        .opacity(d.progress)
                        .rounded(px(14.))
                        .shadow_lg()
                        .border_1()
                        .border_color(t.fg_alpha(0.13))
                        .overflow_hidden()
                        .bg(t.window_surface)
                        .text_color(t.foreground),
                )
                .when(d.closing, |v| v.child(div().absolute().inset_0().occlude()))
                .into_any_element(),
        )
    }
}

#[cfg(all(windows, feature = "visual-tests"))]
impl FugueWorkspace {
    pub(in crate::workspace_view) fn check_schedule_dialog(&self, name: &str) {
        let d = self.services.dialog.as_ref().unwrap();
        assert!(!d.closing);
        if name.ends_with("-range") {
            let selected = d.selection.as_ref().expect("dragged run detail");
            assert_eq!(selected.row, 0);
            assert!(d.rows[0].detail[selected.range()].contains("Review"));
        } else if name.ends_with("-live") {
            assert_eq!(d.rows.len(), 1);
            assert_eq!(d.rows[0].number, Some(7));
            assert_eq!(d.rows[0].outcome, "completed");
        } else if name.ends_with("-empty") {
            assert!(d.rows.is_empty());
        } else if name.ends_with("-delete") {
            assert!(d.delete_id().is_some() && !d.confirm && d.poll.is_none());
        } else {
            assert_eq!(d.rows.len(), 6);
            assert!(d.poll.is_some());
        }
    }
    pub(in crate::workspace_view) fn history_scroll_probe(&self, held: bool) -> (f32, f32, f32) {
        let d = self.services.dialog.as_ref().unwrap();
        assert_eq!(d.indicator.held(), held);
        let b = d.scroll.bounds();
        let limit = f32::from(d.scroll.max_offset().height);
        assert!(limit > 0., "Expected long run history, viewport {b:?}");
        self.check_schedule_dialog("settings-schedules-runs-range");
        (f32::from(b.right()) - 6., f32::from(b.top()) + 12., -f32::from(d.scroll.offset().y) / limit)
    }

    pub(in crate::workspace_view) fn schedule_dialog_closed(&self) -> bool {
        self.services.dialog.is_none()
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    fn model() -> Schedule {
        Schedule {
            tasks: vec![json!({"id":"first","name":"  Example  "})],
            runs: vec![
                json!({"id":"row","taskID":"first","triggerKind":"manual","runNumber":3,"outcome":"failed","detail":"Retry"}),
                json!({"taskID":"other","outcome":"completed"}),
            ],
            ..Default::default()
        }
    }
    #[test]
    fn dragging_across_a_double_clicked_word_keeps_both_edges_and_utf8_boundaries() {
        let text = "检查 café status";
        let start = text.find("café").unwrap();
        let end = start + "café".len();
        let unit = DragUnit::Word(word_at(text, start + 1));
        assert_eq!(unit.endpoints(text, start, start + 2), (start, end));
        assert_eq!(unit.endpoints(text, start, 0), (end, 0));
        assert_eq!(unit.endpoints(text, end, start), (start, end));
        assert_eq!(unit.endpoints(text, end, end + 2), (start, text.len()));
        assert_eq!(unit.endpoints(text, start, text.len()), (start, text.len()));
        assert_eq!(DragUnit::All.endpoints(text, end, start), (0, text.len()));
        assert_eq!(DragUnit::Character.endpoints(text, start, 0), (start, 0));
    }

    #[test]
    fn a_refresh_keeps_the_selected_run_only_while_its_detail_is_unchanged() {
        let mut dialog = Dialog::new(&model(), "first".into(), false).unwrap();
        dialog.selection = Some(DetailSelection { row: 0, anchor: 5, head: 0, drag: None });
        let mut next = json!({"runs":[
            {"id":"new", "outcome":"completed","detail":"Retry"},
            {"id":"row", "outcome":"failed","detail":"Retry"}
        ]});
        assert!(dialog.accept(dialog.instance, Some(&next)));
        let selected = dialog.selection.as_ref().unwrap();
        assert_eq!(selected.row, 1);
        assert_eq!(&dialog.rows[selected.row].detail[selected.range()], "Retry");
        next["runs"][1]["detail"] = json!("重试");
        assert!(dialog.accept(dialog.instance, Some(&next)));
        assert!(dialog.selection.is_none());
    }

    #[test]
    fn scoped_history_accepts_both_formats_without_cross_task_results() {
        let mut d = Dialog::new(&model(), "first".into(), false).unwrap();
        assert_eq!(d.rows.len(), 1);
        assert!(d.rows[0].manual);
        assert_eq!(d.rows[0].number, Some(3));
        assert!(!d.accept(d.instance,Some(&json!({"runs":[{"id":"row","task_id":"first","trigger_kind":"manual","run_number":3,"outcome":"failed","detail":"Retry"}]}))));
        let next = json!({"runs":(0..50).map(|i|json!({"run_number":i,"outcome":"completed"})).collect::<Vec<_>>()});
        assert!(d.accept(d.instance, Some(&next)));
        assert_eq!(d.rows.len(), 30);
        assert_eq!(d.rows.last().unwrap().number, Some(29));
    }
    #[test]
    fn failed_stale_and_closed_reads_preserve_visible_history() {
        let m = model();
        let mut d = Dialog::new(&m, "first".into(), false).unwrap();
        let previous = Dialog::new(&m, "first".into(), false).unwrap();
        let empty = json!({"runs":[]});
        assert!(!d.accept(previous.instance, Some(&empty)));
        assert!(!d.accept(d.instance, None));
        assert!(!d.accept(d.instance, Some(&json!({"unavailable":true}))));
        assert_eq!(d.rows.len(), 1);
        assert!(d.accept(d.instance, Some(&empty)));
        d.close();
        assert!(!d.accept(d.instance, Some(&json!({"runs":[{"id":"late"}]}))));
        assert!(d.rows.is_empty());
        assert_eq!(INTERVAL.as_secs(), 3);
    }
    #[test]
    fn deletion_is_scoped_and_cancel_is_default() {
        let mut d = Dialog::new(&model(), "first".into(), true).unwrap();
        assert_eq!(d.name, "Example");
        assert!(d.rows.is_empty() && !d.confirm);
        assert_eq!(d.delete_id(), Some("first"));
        assert!(Dialog::new(&model(), "other".into(), true).is_none());
        d.close();
        assert_eq!(d.delete_id(), None);
    }
    #[test]
    fn calendar_metadata_respects_server_expiry_and_today() {
        let mut s = model();
        s.calendar_details(&json!({"calendars":[{"id":"cn","label":"China","status":"rest"}]}),
            &json!({"tasks":[{"id":"first","calendar_expired":true},{"id":"other","calendar_expired":false}]}));
        assert_eq!(s.today.unwrap()["status"], "rest");
        assert_eq!(s.expired.len(), 1);
        assert!(s.expired.contains("first"));
    }
}
