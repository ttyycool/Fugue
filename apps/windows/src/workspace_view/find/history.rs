//! Alternate-screen result list below the pane's native-style Find field.
use super::*;
use std::{cell::Cell, ops::Range, rc::Rc, time::Instant};
use unicode_segmentation::UnicodeSegmentation;

#[derive(Default)]
pub(super) struct Panel {
    pub(in crate::workspace_view) collapsed: bool,
    copied: Option<(usize, Instant)>,
    scroll: gpui::ScrollHandle,
    selected: Cell<Option<usize>>,
    glide: Rc<Cell<Option<(Instant, Pixels)>>>,
}

impl Panel {
    fn follow(&self, target: Option<usize>, reduced: bool) -> impl IntoElement {
        let scroll = self.scroll.clone();
        let glide = self.glide.clone();
        if self.selected.replace(target) != target {
            // Reduced motion must reveal the target in this prepaint, even if
            // there will be no subsequent UI events or animation frames.
            if reduced {
                if let Some(index) = target {
                    scroll.scroll_to_item(index);
                }
            }
            glide.set(target.map(|_| (Instant::now(), scroll.offset().y)));
        }
        gpui::canvas(
            |_, _, _| (),
            move |_, _, w, _| {
                let Some((start, from)) = glide.get() else {
                    return;
                };
                let Some(row) = target.and_then(|i| scroll.bounds_for_item(i)) else {
                    return;
                };
                let dest = (scroll.bounds().center().y - row.center().y)
                    .clamp(-scroll.max_offset().height, px(0.));
                let t = if reduced {
                    1.
                } else {
                    (start.elapsed().as_secs_f32() / 0.12).min(1.)
                };
                let next = from + (dest - from) * settings_switch::ease_out(t);
                if next != scroll.offset().y {
                    scroll.set_offset(gpui::point(px(0.), next));
                    // A paint callback changes the offset after layout. Paint
                    // the final position too, including a one-frame jump.
                    w.request_animation_frame();
                }
                if t >= 1. || from == dest {
                    glide.set(None)
                } else {
                    w.request_animation_frame();
                }
            },
        )
        .absolute()
        .inset_0()
    }
}

// SwiftUI truncates the final visible line in the middle. GPUI's plain
// line clamp clips its tail, including filenames and trailing matches.
fn preview_text(
    text: &str,
    highlights: &[Range<usize>],
    width: Pixels,
    limit: usize,
    window: &Window,
) -> (String, Vec<Range<usize>>, usize) {
    let original = |lines| (text.to_owned(), highlights.to_vec(), lines);
    let mut run = window.text_style().to_run(text.len());
    run.font.family = "Cascadia Mono".into();
    let sys = window.text_system();
    let size = px(11.5);
    let width = (width - px(1.)).max(px(1.));
    // GPUI 0.2.2 caches wraps by text, font and width, without the line
    // limit. Always measure the full (at most 160-grapheme) snippet so a
    // collapsed row cannot supply stale wrap positions after selection.
    let Ok(lines) = sys.shape_text(
        text.to_owned().into(),
        size,
        std::slice::from_ref(&run),
        Some(width),
        None,
    ) else {
        return original(1);
    };
    let [line] = lines.as_slice() else {
        return original(lines.len().clamp(1, limit));
    };
    if line.wrap_boundaries.len() < limit {
        return original(line.wrap_boundaries.len() + 1);
    }
    let boundary = line.wrap_boundaries[limit - 2];
    let layout = &line.unwrapped_layout;
    let start = layout.runs[boundary.run_ix].glyphs[boundary.glyph_ix].index;
    run.len = "…".len();
    let ellipsis = sys.shape_line("…".into(), size, &[run], None).width;
    let available = (width - ellipsis).max(px(0.));
    let origin = layout.x_for_index(start);
    let mut head = origin + available * 0.5;
    if let Some(first) = highlights.first() {
        // Keep the whole first match when it fits in this line.
        let end = layout.x_for_index(first.end);
        if end <= origin + available {
            head = head.max(end);
        }
    }
    let tail = layout.width - (available - (head - origin));
    let left = layout.index_for_x(head).unwrap_or(text.len());
    let right = layout.index_for_x(tail).unwrap_or(text.len());
    let (shown, ranges) = elide_middle(text, highlights, left, right);
    (shown, ranges, limit)
}

// Shape offsets are byte positions and may lie inside a composed character.
// Only the preview is abbreviated. The copy action uses the complete record.
fn elide_middle(
    text: &str,
    highlights: &[Range<usize>],
    left: usize,
    right: usize,
) -> (String, Vec<Range<usize>>) {
    let boundaries = || text.grapheme_indices(true).map(|(i, _)| i);
    let prefix = boundaries().take_while(|&i| i <= left).last().unwrap_or(0);
    let suffix = boundaries().find(|&i| i > right).unwrap_or(text.len());
    let preview = format!("{}…{}", &text[..prefix], &text[suffix..]);
    let offset = prefix + "…".len();
    let ranges = highlights
        .iter()
        .filter_map(|r| {
            if r.end <= prefix {
                Some(r.clone())
            } else if r.start >= suffix {
                Some(offset + (r.start - suffix)..offset + (r.end - suffix))
            } else {
                None
            }
        })
        .collect();
    (preview, ranges)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn history_ellipsis_keeps_whole_graphemes_and_remaps_both_highlights() {
        let text = "匹配e\u{301}中间👩‍💻末项";
        let last = text.find('末').unwrap();
        let middle = text.find('中').unwrap();
        let (shown, spans) = elide_middle(
            text,
            &[0.."匹配".len(), middle..last, last..text.len()],
            text.find('\u{301}').unwrap(),
            text.find('💻').unwrap(),
        );
        assert_eq!(shown, "匹配…末项");
        assert_eq!(
            spans.iter().map(|r| &shown[r.clone()]).collect::<Vec<_>>(),
            ["匹配", "末项"]
        );
    }

    #[test]
    fn clipped_matches_cannot_color_the_inserted_ellipsis() {
        let (shown, spans) = elide_middle("before stem after", &[4..8, 9..15], 6, 11);
        assert_eq!(shown, "before…after");
        assert!(spans.is_empty());
        assert_eq!(elide_middle("文", &[0..3], 0, 3), ("…".to_owned(), vec![]));
    }
}

fn copy_icon(ink: Hsla) -> impl IntoElement {
    let sheet = move || {
        div()
            .absolute()
            .w(px(8.))
            .h(px(9.))
            .rounded(px(1.8))
            .border_1()
            .border_color(ink)
    };
    div()
        .relative()
        .size(px(12.))
        .child(sheet().top_0().right_0())
        .child(sheet().bottom_0().left_0())
}
fn history_icon(ink: Hsla, up: bool) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |b, _, w, _| {
            let mut path = gpui::PathBuilder::stroke(px(1.2));
            let p = |x, y| b.origin + gpui::point(px(x), px(y));
            if up {
                path.move_to(p(1., 1.));
                path.line_to(p(11., 1.));
                path.move_to(p(2.5, 7.));
                path.line_to(p(6., 3.5));
                path.line_to(p(9.5, 7.));
                path.move_to(p(6., 3.5));
                path.line_to(p(6., 12.));
            } else {
                path.move_to(p(1., 6.));
                for i in 1..=27 {
                    let theta = std::f32::consts::PI + i as f32 * std::f32::consts::TAU / 30.;
                    path.line_to(p(6. + 5. * theta.cos(), 6. + 5. * theta.sin()));
                }
                path.move_to(p(0., 3.));
                path.line_to(p(1., 6.));
                path.line_to(p(4., 5.));
                path.move_to(p(6., 3.));
                path.line_to(p(6., 6.));
                path.line_to(p(8.5, 7.5));
            }
            if let Ok(p) = path.build() {
                w.paint_path(p, ink);
            }
        },
    )
    .size(px(12.))
    .flex_shrink_0()
}
impl FugueWorkspace {
    fn copy_find_hit(&mut self, id: Uuid, key: &str, cx: &mut Context<Self>) {
        let Some(bar) = self.find_bars.get_mut(&id) else {
            return;
        };
        // A new frame may have inserted lines since the pointer went down.
        // History results are unique by text, not by their current position.
        let Some((index, hit)) = bar
            .search
            .history
            .hits
            .iter()
            .enumerate()
            .find(|(_, hit)| hit.text.as_ref() == key)
        else {
            return;
        };
        let text = hit.copy(bar.search.history.selected == Some(index));
        let mark = Instant::now();
        bar.history.copied = Some((index, mark));
        self.copy_text(text, cx);
        cx.notify();
        cx.spawn(async move |weak, cx| {
            cx.background_executor()
                .timer(Duration::from_millis(1200))
                .await;
            let _ = weak.update(cx, |v, cx| {
                if let Some(bar) = v.find_bars.get_mut(&id) {
                    if bar
                        .history
                        .copied
                        .as_ref()
                        .is_some_and(|(_, at)| *at == mark)
                    {
                        bar.history.copied = None;
                        cx.notify();
                    }
                }
            });
        })
        .detach();
    }

    pub(super) fn find_history(
        &self,
        id: Uuid,
        width: Pixels,
        window: &Window,
        cx: &mut Context<Self>,
    ) -> impl IntoElement {
        let t = self.find_theme();
        let bar = &self.find_bars[&id];
        let panel = &bar.history;
        let results = &bar.search.history;
        let collapsed = panel.collapsed;
        let heading = self
            .tr("History Matches (%d)")
            .replace("%d", &results.total.to_string());
        let button = |action: Control, label: &'static str| {
            div()
                .flex()
                .items_center()
                .justify_center()
                .size(px(20.))
                .flex_shrink_0()
                .cursor_pointer()
                .relative()
                .when(
                    self.chrome_press == Some(ChromeControl::Find(id, action)),
                    |d| d.hover(|hover| hover.opacity(0.6)),
                )
                .child(
                    self.tips
                        .anchor(ChromeControl::Find(id, action), label, String::new()),
                )
        };
        let browse = self.tr("Scroll terminal up to browse history");
        let toggle = self.tr(if collapsed {
            "Expand History Matches"
        } else {
            "Collapse History Matches"
        });
        let copy = self.tr("Copy matched text");
        let header = div()
            .flex_shrink_0()
            .w_full()
            .h(px(28.))
            .px(px(10.))
            .flex()
            .items_center()
            .gap(px(6.))
            .text_color(t.secondary)
            .child(history_icon(t.secondary, false))
            .child(
                div()
                    .text_size(px(11.))
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_color(t.foreground)
                    .truncate()
                    .child(heading),
            )
            .child(
                div()
                    .min_w_0()
                    .truncate()
                    .rounded_full()
                    .px(px(5.))
                    .py(px(1.))
                    .bg(t.fg_alpha(0.08))
                    .font_weight(FontWeight::MEDIUM)
                    .text_size(px(10.))
                    .child(match &results.agent {
                        Some(name) if name.is_empty() => self.tr("Transcript").to_string(),
                        Some(name) => name.clone(),
                        None => self.tr("Screen History").to_string(),
                    }),
            )
            .child(div().flex_1().min_w(px(4.)))
            .when(results.alternate, |d| {
                d.child(
                    button(Control::Browse, browse)
                        .id("find-history-up")
                        .child(history_icon(t.secondary, true))
                        .primary_action(
                            ChromeControl::Find(id, Control::Browse),
                            cx,
                            move |v, _, _| {
                                if let Some(pane) =
                                    v.active_session().and_then(|s| s.panes.get(&id))
                                {
                                    pane.browse_alt_history();
                                }
                            },
                        ),
                )
            })
            .child(
                button(Control::Collapse, toggle)
                    .id("find-history-collapse")
                    .child(crate::chrome::chevron(
                        if collapsed { "down" } else { "up" },
                        10.,
                    ))
                    .primary_action(
                        ChromeControl::Find(id, Control::Collapse),
                        cx,
                        move |v, _, cx| {
                            if let Some(bar) = v.find_bars.get_mut(&id) {
                                bar.history.collapsed = !bar.history.collapsed;
                                bar.history.selected.set(None);
                            }
                            cx.notify();
                        },
                    ),
            );
        let list = div()
            .id(SharedString::from(format!("find-history-{id}")))
            .map(|d| self.block_terminal_drop(d))
            .relative()
            .w_full()
            .max_w(px(360.))
            .flex()
            .flex_col()
            .flex_shrink_0()
            .rounded(px(8.))
            .bg(t.chrome)
            .shadow(vec![gpui::BoxShadow {
                color: hsla(0., 0., 0., if t.dark { 0.35 } else { 0.14 }),
                offset: gpui::point(px(0.), px(4.)),
                blur_radius: px(12.),
                spread_radius: px(0.),
            }])
            .occlude()
            .cursor_default()
            .on_any_mouse_down(|_, _, cx| cx.stop_propagation())
            .on_scroll_wheel(|_, _, cx| cx.stop_propagation())
            .child(
                div()
                    .absolute()
                    .inset_0()
                    .rounded(px(8.))
                    .border_1()
                    .border_color(t.border),
            )
            .child(header);
        if collapsed {
            return list;
        }
        let mut rows = div()
            .id("find-history-lines")
            .flex()
            .flex_col()
            .gap(px(2.))
            .w_full()
            .max_h(px(240.))
            .p(px(5.))
            .overflow_y_scroll()
            .track_scroll(&panel.scroll)
            .on_scroll_wheel(cx.listener(move |v, _: &gpui::ScrollWheelEvent, _, cx| {
                // A manual wheel gesture owns the scroll position immediately,
                // even during the 120 ms animation after a keyboard jump.
                if let Some(bar) = v.find_bars.get_mut(&id) {
                    bar.history.glide.set(None);
                }
                if matches!(v.chrome_press, Some(ChromeControl::Find(owner, Control::Copy(_) | Control::Row(_))) if owner == id) {
                    v.chrome_press = None;
                    cx.notify();
                }
            }));
        for (index, hit) in results.hits.iter().enumerate() {
            let selected = results.selected == Some(index);
            let copied = panel
                .copied
                .as_ref()
                .is_some_and(|(row, _)| *row == index);
            let copy_key = hit.text.clone();
            let select_key = hit.text.clone();
            let fg = if selected {
                t.accent_on_solid
            } else {
                t.foreground
            };
            let sub = if selected {
                fg.opacity(0.78)
            } else {
                t.secondary
            };
            let bg = if selected {
                hsla(0., 0., 1., 0.26)
            } else {
                let color: Hsla = rgb(if t.dark { 0x805d39 } else { 0xe7b471 }).into();
                color.opacity(0.75)
            };
            let line_limit = if selected { 4 } else { 2 };
            // Deduct list padding, row padding, gap and the copy button.
            let (preview, ranges, line_count) = preview_text(
                &hit.snippet,
                &hit.highlights,
                width - px(10. + 16. + 6. + 20.),
                line_limit,
                window,
            );
            let snippet =
                gpui::StyledText::new(preview).with_highlights(ranges.into_iter().map(|range| {
                    (
                        range,
                        gpui::HighlightStyle {
                            background_color: Some(bg),
                            font_weight: Some(FontWeight::SEMIBOLD),
                            ..Default::default()
                        },
                    )
                }));
            let context = |s: &Arc<str>| {
                div()
                    .truncate()
                    .text_color(sub)
                    .text_size(px(11.))
                    .line_height(px(14.))
                    .child(s.to_string())
            };
            let text = div()
                .flex_1()
                .min_w_0()
                .flex()
                .flex_col()
                .gap(px(2.))
                .font_family("Cascadia Mono")
                .when_some(hit.before.as_ref().filter(|_| selected), |d, s| {
                    d.child(context(s))
                })
                .child(
                    div()
                        // An auto-height scroll view first measures the row at
                        // its unconstrained width. Reserve the wrapped height so
                        // expanded text never pushes the previous row offscreen.
                        .h(px(15. * line_count as f32))
                        .flex_shrink_0()
                        .text_color(fg)
                        .text_size(px(11.5))
                        .line_height(px(15.))
                        .line_clamp(line_limit)
                        .overflow_hidden()
                        .child(snippet),
                )
                .when_some(hit.after.as_ref().filter(|_| selected), |d, s| {
                    d.child(context(s))
                });
            let action = button(Control::Copy(index), copy)
                .id(("copy-history", index))
                .when_else(
                    copied,
                    |d| {
                        d.child(session_switcher::tick(if selected {
                            fg
                        } else {
                            rgb(0x34c759).into()
                        }))
                    },
                    |d| d.child(copy_icon(sub)),
                )
                .primary_action(
                    ChromeControl::Find(id, Control::Copy(index)),
                    cx,
                    move |v, _, cx| {
                        v.copy_find_hit(id, &copy_key, cx);
                    },
                );
            rows = rows.child(
                div()
                    .id(("history-line", index))
                    .w_full()
                    .flex()
                    .items_start()
                    .gap(px(6.))
                    .flex_shrink_0()
                    .px(px(8.))
                    .py(px(5.))
                    .rounded(px(6.))
                    .cursor_pointer()
                    .when(selected, |d| d.bg(t.accent_solid))
                    .child(text)
                    .child(action)
                    .primary_action(
                        ChromeControl::Find(id, Control::Row(index)),
                        cx,
                        move |v, w, cx| {
                            let Some(bar) = v.find_bars.get_mut(&id) else {
                                return;
                            };
                            let Some(index) = bar
                                .search
                                .history
                                .hits
                                .iter()
                                .position(|item| item.text == select_key)
                            else {
                                return;
                            };
                            bar.search.history.selected = Some(index);
                            bar.navigated = true;
                            v.resume_find(id, w);
                            cx.notify();
                        },
                    ),
            );
        }
        list.child(
            div()
                .w_full()
                .flex_shrink_0()
                .h(px(1.))
                .bg(t.border.opacity(0.5)),
        )
        .child(rows)
        .child(panel.follow(
            results.selected,
            self.prefs.motion == Motion::Off || crate::config::reduce_motion(),
        ))
    }
}
