//! Changes uses fixed row heights unless wrapping is on. Track the full
//! document's extent even when the visible part is a small slice.
use super::super::changes::Patch;
use super::*;
use std::{cell::Cell, collections::HashMap, ops::Range, rc::Rc};
use unicode_width::UnicodeWidthStr;

const PREVIEW: usize = 240;
const STEP: usize = 32;
const OVERSCAN: f32 = 480.;
const FOLD: f32 = 0.14;
const HEADER: f32 = 34.;
const CARD_PADDING: f32 = 12.; // border + gap between cards

#[derive(Clone, Copy, Debug, PartialEq)]
enum RowKind {
    Hunk(usize),
    Line(usize),
    More(usize),
}
impl RowKind {
    fn height(self) -> f32 {
        match self {
            Self::Hunk(_) => 22.,
            Self::Line(_) => 18.,
            Self::More(_) => 26.,
        }
    }
}
#[derive(Default)]
struct Rows {
    items: Vec<RowKind>,
    offsets: Vec<f32>,
    width: f32,
    wrapped: Rc<Cell<f32>>,
}
impl Rows {
    fn new(file: &Patch, all: bool) -> Self {
        let mut result = Self {
            offsets: vec![0.],
            ..Default::default()
        };
        let mut shown = 0;
        let mut rest = 0;
        let mut widest = 0;
        for (n, line) in file.lines.iter().enumerate() {
            if line.mark == '@' {
                if rest > 0 {
                    result.add(RowKind::More(rest));
                }
                rest = 0;
                shown = 0;
                result.add(RowKind::Hunk(n));
            } else if all || shown < PREVIEW {
                let columns = line
                    .text
                    .split('\t')
                    .map(UnicodeWidthStr::width)
                    .sum::<usize>()
                    + line.text.matches('\t').count() * 4;
                widest = widest.max(columns);
                result.add(RowKind::Line(n));
                shown += 1;
            } else {
                rest += 1;
            }
        }
        if rest > 0 {
            result.add(RowKind::More(rest));
        }
        result.width = (92.5 + widest as f32 * 6.25).ceil();
        result
    }
    fn add(&mut self, item: RowKind) {
        self.offsets.push(self.height() + item.height());
        self.items.push(item);
    }
    fn height(&self) -> f32 {
        self.offsets.last().copied().unwrap_or(0.)
    }
    fn window(&self, top: f32, viewport: f32) -> Range<usize> {
        let bucket = (viewport / 256.).ceil().max(1.) * 256.;
        let start = -top - OVERSCAN;
        let end = -top + bucket + OVERSCAN;
        if self.items.is_empty() || end <= 0. || start >= self.height() {
            return 0..0;
        }
        let step = |y| self.offsets.partition_point(|&v| v <= y).saturating_sub(1) / STEP;
        (step(start) * STEP)..((step(end) + 1) * STEP).min(self.items.len())
    }
}
#[derive(Default)]
pub(super) struct Layout {
    rows: Vec<Rows>,
    transitions: HashMap<String, (Instant, f32)>,
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(super) built: Cell<usize>,
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    target: Rc<Cell<Option<gpui::Bounds<Pixels>>>>,
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    more: Rc<Cell<Option<gpui::Bounds<Pixels>>>>,
}

fn progress(from: f32, to: f32, time: f32) -> f32 {
    from + (to - from) * Motion::ease_in_out((time / FOLD).clamp(0., 1.))
}

impl Layout {
    fn fraction(&self, path: &str, closed: bool, now: Instant) -> f32 {
        let end = if closed { 0. } else { 1. };
        self.transitions.get(path).map_or(end, |(at, from)| {
            progress(*from, end, now.saturating_duration_since(*at).as_secs_f32())
        })
    }
}
impl Inspector {
    pub(super) fn reset_changes(&mut self) {
        let d = &mut self.data;
        let files = d.git.as_ref().map_or(&[][..], |g| g.files.as_slice());
        let paths = files
            .iter()
            .map(|f| f.path.as_str())
            .collect::<HashSet<_>>();
        d.collapsed.retain(|path| paths.contains(path.as_str()));
        d.expanded.retain(|path| paths.contains(path.as_str()));
        self.diff_text = conversation::Timeline::patches(files);
        d.diff = Layout {
            rows: files
                .iter()
                .map(|f| Rows::new(f, d.expanded.contains(&f.path)))
                .collect(),
            ..Default::default()
        };
        if files.is_empty() {
            self.change_scroll = ScrollHandle::new();
        }
    }
    pub(super) fn fold_changes(&mut self, only: Option<&str>, closed: bool) {
        let d = &mut self.data;
        let Some(g) = &d.git else { return };
        let now = Instant::now();
        for f in &g.files {
            let old = d.collapsed.contains(&f.path);
            if old == closed || only.is_some_and(|path| path != f.path) {
                continue;
            }
            let from = d.diff.fraction(&f.path, old, now);
            d.diff.transitions.insert(f.path.clone(), (now, from));
            if closed {
                d.collapsed.insert(f.path.clone());
            } else {
                d.collapsed.remove(&f.path);
            }
        }
        self.diff_text.clear();
    }
    pub(super) fn animate_changes(&mut self, motion: Motion, w: &mut Window) {
        let transitions = &mut self.data.diff.transitions;
        if transitions.is_empty() {
            return;
        }
        if motion == Motion::Off || crate::config::reduce_motion() {
            transitions.clear();
            return;
        }
        transitions.retain(|_, (at, _)| at.elapsed().as_secs_f32() < FOLD);
        if !transitions.is_empty() {
            w.request_animation_frame();
        }
    }
    fn expand_patch(&mut self, path: &str) {
        let d = &mut self.data;
        let Some((idx, f)) = d
            .git
            .as_ref()
            .and_then(|g| g.files.iter().enumerate().find(|(_, f)| f.path == path))
        else {
            return;
        };
        d.expanded.insert(path.to_string());
        d.diff.rows[idx] = Rows::new(f, true);
    }
}

fn gutter(n: Option<u64>) -> gpui::Div {
    div()
        .w(px(24.))
        .text_right()
        .child(n.map_or(String::new(), |n| n.to_string()))
}
fn bubble(ink: Hsla) -> impl IntoElement {
    div()
        .relative()
        .w(px(12.))
        .h(px(10.))
        .border_1()
        .border_color(ink)
        .rounded(px(3.))
        .child(
            div()
                .absolute()
                .top(px(3.5))
                .left(px(2.5))
                .w(px(5.))
                .h(px(1.))
                .bg(ink),
        )
        .child(
            div()
                .absolute()
                .left(px(4.5))
                .top(px(1.5))
                .w(px(1.))
                .h(px(5.))
                .bg(ink),
        )
        .child(
            div()
                .absolute()
                .left(px(2.))
                .bottom(px(-2.))
                .size(px(2.))
                .bg(ink),
        )
}

impl Agents {
    fn patch_body(
        &self,
        index: usize,
        file: &Patch,
        top: f32,
        viewport: f32,
        p: Palette,
        c: Colors,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        let i = &self.inspector;
        let rows = &i.data.diff.rows[index];
        let wrap = i.wrap;
        let range = if wrap {
            0..rows.items.len()
        } else {
            rows.window(top, viewport)
        };
        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
        i.data.diff.built.set(i.data.diff.built.get() + range.len());
        let zh = self.language.is_chinese();
        let dark = self.theme.dark;
        let width = if wrap { 0. } else { rows.width };
        let mut body = div()
            .id(("change-lines", index))
            .relative()
            .w_full()
            .font_family("Consolas")
            .text_size(px(11.2))
            .line_height(px(14.))
            .when(!wrap, column::horizontal)
            .child(div().h(px(rows.offsets[range.start])).w(px(width)));
        for idx in range.clone() {
            match rows.items[idx] {
                RowKind::Hunk(n) => {
                    body = body.child(
                        div()
                            .w_full()
                            .h(px(22.))
                            .px(px(10.))
                            .flex()
                            .items_center()
                            .bg(c.blue.opacity(if dark { 0.10 } else { 0.07 }))
                            .text_color(rgb(if dark { 0x93c5fd } else { 0x1e4ed8 }))
                            .text_size(px(10.8))
                            .child(div().min_w_0().truncate().child(file.lines[n].text.clone())),
                    );
                }
                RowKind::More(count) => {
                    let path = file.path.clone();
                    let more = div().id(("change-rest", idx)).relative();
                    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
                    let more = {
                        let save = i.data.diff.more.clone();
                        more.child(
                            gpui::canvas(|_, _, _| (), move |b, _, _, _| save.set(Some(b)))
                                .absolute()
                                .inset_0(),
                        )
                    };
                    body = body.child(
                        more.h(px(26.))
                            .flex()
                            .items_center()
                            .px(px(12.))
                            .text_color(c.blue)
                            .text_size(px(11.))
                            .font_weight(FontWeight::MEDIUM)
                            .cursor_pointer()
                            .child(if zh {
                                format!("显示剩余 {count} 行…")
                            } else {
                                format!("Show {count} more lines…")
                            })
                            .on_click(cx.listener(move |v, _, _, cx| {
                                v.inspector.expand_patch(&path);
                                cx.notify();
                            })),
                    );
                }
                RowKind::Line(n) => {
                    let line = &file.lines[n];
                    let (ink, bg, gutter_bg) = match line.mark {
                        '+' => (
                            c.green,
                            if dark { 0.12 } else { 0.09 },
                            if dark { 0.24 } else { 0.18 },
                        ),
                        '-' => (
                            c.red,
                            if dark { 0.13 } else { 0.09 },
                            if dark { 0.25 } else { 0.18 },
                        ),
                        _ => (c.weak, 0., 0.),
                    };
                    let tint = match (line.mark, dark) {
                        ('+', true) => Hsla::from(rgb(0x22c55e)),
                        ('-', true) => Hsla::from(rgb(0xef4444)),
                        _ => ink,
                    };
                    let changed = bg > 0.;
                    let mut line_view = div()
                        .id(("change-line", n))
                        .group("diff-line")
                        .relative()
                        .min_w(gpui::relative(1.))
                        .when(!wrap, |s| s.w(px(width)).h(px(18.)))
                        .flex()
                        .items_start()
                        .min_h(px(18.))
                        .border_l(px(2.5))
                        .border_color(ink.opacity(if changed { 1. } else { 0. }))
                        .when(changed, |s| s.bg(tint.opacity(bg)))
                        .child(
                            div()
                                .flex()
                                .gap(px(2.))
                                .px(px(4.))
                                .py(px(2.))
                                .flex_shrink_0()
                                .text_size(px(10.2))
                                .text_color(c.weak.opacity(0.78))
                                .when(changed, |s| s.bg(tint.opacity(gutter_bg)))
                                .child(gutter(line.old))
                                .child(gutter(line.new)),
                        )
                        .child(
                            div()
                                .w(px(12.))
                                .flex_shrink_0()
                                .text_center()
                                .text_size(px(11.))
                                .font_weight(FontWeight::MEDIUM)
                                .text_color(ink)
                                .py(px(2.))
                                .child(line.mark.to_string()),
                        )
                        .child(
                            div()
                                .py(px(2.))
                                .pr(px(10.))
                                .when(line.mark == '\\', |s| s.text_color(c.weak))
                                .when(wrap, |s| s.min_w_0().flex_1().whitespace_normal())
                                .when(!wrap, |s| s.flex_shrink_0().whitespace_nowrap())
                                .child(self.diff_line(index, n, p, cx)),
                        );
                    if let Some(number) = line.new.or(line.old) {
                        let path = file.path.clone();
                        let name = basename(&path);
                        let hint = if zh {
                            format!("引用此行 @{name}:L{number} 到输入框")
                        } else {
                            format!("Cite @{name}:L{number}")
                        };
                        let theme = self.theme;
                        line_view = line_view.child(
                            div()
                                .id(("cite-diff-line", n))
                                .absolute()
                                .right_0()
                                .top_0()
                                .occlude()
                                .w(px(24.))
                                .h(px(18.))
                                .flex()
                                .items_center()
                                .justify_center()
                                .opacity(0.)
                                .group_hover("diff-line", |s| s.opacity(1.))
                                .child(bubble(c.blue))
                                .tooltip(move |_, cx| {
                                    update_notice::detail(hint.clone(), theme, cx)
                                })
                                .on_click(cx.listener(move |v, _, _, cx| {
                                    v.inspector.diff_text.clear();
                                    v.cite(&path, Some(number), cx);
                                })),
                        );
                    }
                    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
                    if line.text == "after" {
                        let save = i.data.diff.target.clone();
                        line_view = line_view.child(
                            gpui::canvas(|_, _, _| (), move |b, _, _, _| save.set(Some(b)))
                                .absolute()
                                .inset_0(),
                        );
                    }
                    body = body.child(line_view);
                }
            }
        }
        let height = rows.wrapped.clone();
        body.child(
            div()
                .h(px(rows.height() - rows.offsets[range.end]))
                .w(px(width)),
        )
        .when(wrap, |s| {
            s.child(
                gpui::canvas(
                    move |b, _, _| height.set(f32::from(b.size.height)),
                    |_, _, _, _| (),
                )
                .absolute()
                .inset_0(),
            )
        })
        .into_any_element()
    }
}

impl Agents {
    pub(super) fn changes(
        &self,
        width: f32,
        p: Palette,
        c: Colors,
        w: &Window,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        let i = &self.inspector;
        let git = i.data.git.as_ref().unwrap();
        let zh = self.language.is_chinese();
        if !git.repo {
            return self.repository_empty(
                git.repo,
                if zh {
                    "当前目录不是 Git 仓库"
                } else {
                    "Not a Git repository"
                },
                if zh {
                    "切换到代码仓库目录后，这里会实时展示变更文件和行级 Diff。"
                } else {
                    "Open a repository to see file changes and line diffs."
                },
                p,
            );
        }
        if git.files.is_empty() {
            return self.repository_empty(
                git.repo,
                format!(
                    "{} · {}",
                    if zh {
                        "工作区干净"
                    } else {
                        "Working tree clean"
                    },
                    git.branch
                ),
                if zh {
                    "Agent 修改文件后，这里会自动展示新增、删除行统计与 Patch。"
                } else {
                    "Changes will appear here as the agent edits files."
                },
                p,
            );
        }
        let mut list = div()
            .id("agents-changes")
            .w_full()
            .flex_1()
            .min_h_0()
            .map(column::vertical)
            .track_scroll(&i.change_scroll)
            .p(px(10.));
        let mut n = 0;
        let mut top = 10. + f32::from(i.change_scroll.offset().y);
        let viewport = f32::from(w.viewport_size().height) - 87.;
        let now = Instant::now();
        let theme = self.theme;
        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
        i.data.diff.built.set(0);
        for (index, file) in git
            .files
            .iter()
            .enumerate()
            .filter(|(_, f)| i.matches(&f.path))
        {
            n += 1;
            let path = file.path.clone();
            let collapsed = i.data.collapsed.contains(&path);
            let fraction = i.data.diff.fraction(&path, collapsed, now);
            let folder = path.ends_with('/');
            let dir = path
                .trim_end_matches('/')
                .rsplit_once('/')
                .map_or("", |s| s.0)
                .to_string();
            let reveal = path.clone();
            let cite = path.clone();
            let copy = path.clone();
            let status = if file.status.contains('D') {
                c.red
            } else if file.status.contains(['?', 'A']) {
                c.green
            } else if file.status.contains('R') {
                c.blue
            } else {
                rgb(if theme.dark { 0xfbbf24 } else { 0xd97706 }).into()
            };
            let header = div()
                .id(("agents-change", index))
                .group("change-head")
                .relative()
                .h(px(HEADER))
                .w_full()
                .bg(c.header)
                .flex()
                .items_center()
                .px(px(10.))
                .gap(px(7.))
                .child(crate::chrome::chevron(
                    if collapsed { "right" } else { "down" },
                    9.,
                ))
                .child(
                    div()
                        .text_color(status)
                        .font_family("Consolas")
                        .w(px(14.))
                        .text_center()
                        .text_size(px(10.5))
                        .font_weight(FontWeight::BOLD)
                        .child(file.status.clone()),
                )
                .child(
                    div()
                        .min_w_0()
                        .truncate()
                        .text_size(px(12.))
                        .font_weight(FontWeight::SEMIBOLD)
                        .child(basename(&path).to_owned()),
                )
                .child(
                    div()
                        .flex_1()
                        .min_w_0()
                        .truncate()
                        .font_family("Consolas")
                        .text_size(px(11.))
                        .text_color(c.weak)
                        .child(caption::middle_label(w, &dir, 11., (width - 231.).max(60.))),
                )
                .child(
                    div()
                        .group_hover("change-head", |s| s.opacity(0.))
                        .child(counts(file.added, file.removed, c)),
                )
                .child(
                    div()
                        .absolute()
                        .right(px(10.))
                        .top(px(6.))
                        .gap(px(3.))
                        .flex()
                        .bg(c.header)
                        .opacity(0.)
                        .group_hover("change-head", |s| s.opacity(1.))
                        .child(
                            div()
                                .id(("change-cite", index))
                                .size(px(22.))
                                .rounded(px(7.))
                                .hover(move |s| s.bg(p.hover))
                                .tooltip(move |_, cx| {
                                    update_notice::detail(
                                        if zh {
                                            "引用此文件到输入框"
                                        } else {
                                            "Cite file"
                                        },
                                        theme,
                                        cx,
                                    )
                                })
                                .flex()
                                .items_center()
                                .justify_center()
                                .child(bubble(p.muted))
                                .on_click(cx.listener(move |v, _, _, cx| {
                                    cx.stop_propagation();
                                    v.cite(&cite, None, cx);
                                })),
                        )
                        .child(
                            div()
                                .id(("change-open", index))
                                .size(px(22.))
                                .rounded(px(7.))
                                .hover(move |s| s.bg(p.hover))
                                .tooltip(move |_, cx| {
                                    update_notice::detail(
                                        if zh {
                                            "预览完整文件"
                                        } else {
                                            "Preview file"
                                        },
                                        theme,
                                        cx,
                                    )
                                })
                                .flex()
                                .items_center()
                                .justify_center()
                                .child(symbol("▤", p.muted))
                                .on_click(cx.listener(move |v, _, _, cx| {
                                    cx.stop_propagation();
                                    v.open_change(&reveal, cx);
                                })),
                        )
                        .child(
                            div()
                                .id(("change-copy", index))
                                .size(px(22.))
                                .rounded(px(7.))
                                .hover(move |s| s.bg(p.hover))
                                .tooltip(move |_, cx| {
                                    update_notice::detail(
                                        if zh { "复制路径" } else { "Copy path" },
                                        theme,
                                        cx,
                                    )
                                })
                                .flex()
                                .items_center()
                                .justify_center()
                                .child(about::copy_symbol(false, p.muted))
                                .on_click(cx.listener(move |v, _, _, cx| {
                                    cx.stop_propagation();
                                    v.copy_preview(
                                        ClipboardItem::new_string(copy.clone()),
                                        Copied::Path,
                                        cx,
                                    );
                                })),
                        ),
                )
                .on_click(cx.listener(move |v, _, _, cx| {
                    v.inspector.fold_changes(Some(&path), !collapsed);
                    cx.notify();
                }));
            let mut card = div()
                .w_full()
                .mb(px(10.))
                .rounded(px(10.))
                .border_1()
                .border_color(c.border)
                .overflow_hidden()
                .bg(rgb(if theme.dark { 0x111215 } else { 0xf7f8fa }))
                .child(header);
            let rows = &i.data.diff.rows[index];
            top += HEADER;
            let height = if file.binary || file.lines.is_empty() {
                40.
            } else {
                rows.height()
                    .max(if i.wrap { rows.wrapped.get() } else { 0. })
            };
            if fraction > 0. {
                let body = if file.binary || file.lines.is_empty() {
                    let note = match (file.binary, file.status.as_str(), zh) {
                        (true, _, true) => "二进制文件已变更",
                        (true, _, _) => "Binary file changed",
                        (_, "?", true) if folder => "未跟踪的目录",
                        (_, "?", false) if folder => "Untracked folder",
                        (_, "?", true) => "未跟踪的新文件（尚未产生 git diff Patch）",
                        (_, "?", _) => "Untracked file",
                        (_, _, true) => "暂无文本变更片段",
                        _ => "No text diff available",
                    };
                    let path = file.path.clone();
                    div()
                        .min_h(px(40.))
                        .p(px(10.))
                        .flex()
                        .items_center()
                        .gap(px(6.))
                        .text_size(px(11.5))
                        .text_color(c.weak)
                        .child(div().flex_1().child(note))
                        .when(!file.binary && !file.status.contains('D'), |s| {
                            s.child(
                                div()
                                    .id(("open-untracked", index))
                                    .text_color(c.blue)
                                    .child(match (folder, zh) {
                                        (true, true) => "打开目录",
                                        (true, _) => "Open folder",
                                        (_, true) => "查看文件",
                                        _ => "View file",
                                    })
                                    .on_click(
                                        cx.listener(move |v, _, _, cx| v.open_change(&path, cx)),
                                    ),
                            )
                        })
                        .into_any_element()
                } else {
                    self.patch_body(index, file, top, viewport, p, c, cx)
                };
                card = card.child(
                    div()
                        .w_full()
                        .overflow_hidden()
                        .opacity(fraction)
                        .when(fraction < 1., |s| s.h(px(height * fraction)))
                        .child(body),
                );
            }
            top += height * fraction + CARD_PADDING;
            list = list.child(card);
        }
        if git.truncated {
            list = list.child(div().text_size(px(11.)).text_color(p.muted).child(if zh {
                "变更内容已截断"
            } else {
                "Diff truncated"
            }));
        }
        div()
            .size_full()
            .flex()
            .flex_col()
            .child(self.filter_box(Some(n), p, c, cx))
            .child(list)
            .into_any_element()
    }
}

impl Agents {
    fn repository_empty(
        &self,
        clean: bool,
        title: impl Into<SharedString>,
        hint: &'static str,
        p: Palette,
    ) -> gpui::AnyElement {
        let c = colors(self.theme.dark);
        let glyph = gpui::canvas(
            |_, _, _| (),
            move |b, _, w, _| {
                let at = |x, y| b.origin + gpui::point(px(x), px(y));
                let mut path = gpui::PathBuilder::stroke(px(1.8));
                let circle = |path: &mut gpui::PathBuilder, x: f32, y: f32, r: f32| {
                    path.move_to(at(x + r, y));
                    for n in 1..=48 {
                        let angle = n as f32 * std::f32::consts::TAU / 48.;
                        path.line_to(at(x + r * angle.cos(), y + r * angle.sin()));
                    }
                };
                if clean {
                    circle(&mut path, 13., 13., 11.);
                    path.move_to(at(7.8, 13.));
                    path.line_to(at(11.4, 16.6));
                    path.line_to(at(18.2, 9.2));
                } else {
                    path.move_to(at(11., 23.));
                    path.line_to(at(4., 23.));
                    path.line_to(at(4., 2.));
                    path.line_to(at(15., 2.));
                    path.line_to(at(21., 8.));
                    path.line_to(at(21., 11.));
                    path.move_to(at(15., 2.));
                    path.line_to(at(15., 8.));
                    path.line_to(at(21., 8.));
                    path.move_to(at(7., 11.));
                    path.line_to(at(14., 11.));
                    path.move_to(at(7., 15.));
                    path.line_to(at(11., 15.));
                    circle(&mut path, 17.5, 17.5, 4.5);
                    path.move_to(at(20.7, 20.7));
                    path.line_to(at(25., 25.));
                }
                if let Ok(path) = path.build() {
                    w.paint_path(path, if clean { c.green } else { c.weak });
                }
            },
        )
        .size(px(26.));
        div()
            .size_full()
            .flex()
            .flex_col()
            .items_center()
            .justify_center()
            .gap(px(8.))
            .p(px(24.))
            .text_center()
            .child(glyph)
            .child(
                div()
                    .text_color(p.ink)
                    .text_size(px(12.5))
                    .font_weight(FontWeight::SEMIBOLD)
                    .child(title.into()),
            )
            .child(
                div()
                    .max_w(px(260.))
                    .text_size(px(11.5))
                    .line_height(px(16.))
                    .text_color(c.weak)
                    .child(hint),
            )
            .into_any_element()
    }
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl Agents {
    pub(in crate::workspace_view) fn diff_sample(
        &self,
    ) -> (Option<String>, usize, usize, f32, bool) {
        let i = &self.inspector;
        (
            i.diff_text.selected_patch(),
            i.data.diff.built.get(),
            i.data.diff.rows.first().map_or(0, |r| r.items.len()),
            i.change_scroll.max_offset().height.into(),
            i.wrap,
        )
    }
    pub(in crate::workspace_view) fn diff_point(&self, more: bool) -> (f32, f32, f32) {
        let d = &self.inspector.data.diff;
        let b = if more { d.more.get() } else { d.target.get() }.expect("painted row");
        (
            f32::from(b.left()),
            f32::from(b.center().y),
            f32::from(b.right()),
        )
    }
    pub(in crate::workspace_view) fn diff_bottom(&self, cx: &mut Context<Self>) {
        let s = &self.inspector.change_scroll;
        s.set_offset(gpui::point(px(0.), -s.max_offset().height));
        cx.notify();
    }
}

#[cfg(test)]
mod tests {
    use super::super::super::changes::Line;
    use super::*;
    fn file(sizes: &[usize]) -> Patch {
        let mut file = Patch::default();
        for &n in sizes {
            file.lines.push(Line {
                mark: '@',
                text: "@@".into(),
                old: None,
                new: None,
            });
            for k in 0..n {
                file.lines.push(Line {
                    mark: '+',
                    text: format!("\t中文 {k}"),
                    old: None,
                    new: Some(k as u64 + 1),
                });
            }
        }
        file
    }
    #[test]
    fn each_hunk_has_its_own_limit_and_rest_count() {
        let f = file(&[255, 1, 241]);
        let rows = Rows::new(&f, false);
        assert_eq!(rows.items[241], RowKind::More(15));
        assert_eq!(rows.items[242], RowKind::Hunk(256));
        assert_eq!(rows.items[243], RowKind::Line(257));
        assert_eq!(rows.items.last(), Some(&RowKind::More(1)));
        assert_eq!(rows.height(), 3. * 22. + 481. * 18. + 2. * 26.);
        assert!(rows.width >= 92. + 12. * 6.);
        let shown = Rows::new(&f, true);
        assert_eq!(shown.items.len(), f.lines.len());
        assert_eq!(shown.height(), 3. * 22. + 497. * 18.);
    }
    #[test]
    fn large_files_keep_their_scroll_height_at_either_end() {
        let r = Rows::new(&file(&[5000]), true);
        assert_eq!(r.window(1800., 740.), 0..0);
        let first = r.window(0., 740.);
        assert_eq!(first.start, 0);
        assert!(first.end < 100);
        let mid = r.window(-32000., 740.);
        assert_eq!(mid.start % 32, 0);
        assert!(r.offsets[mid.start] <= 32000. - 480. && r.offsets[mid.end] > 32000. + 740. + 480.);
        let end = r.window(740. - r.height(), 740.);
        assert_eq!(end.end, r.items.len());
        assert_eq!(
            r.offsets[end.start] + (r.height() - r.offsets[end.start]),
            90022.
        );
    }
    #[test]
    fn reversed_folds_start_at_the_current_height() {
        let partial = progress(1., 0., 0.06);
        assert!(partial > 0. && partial < 1.);
        assert_eq!(progress(partial, 1., 0.), partial);
        assert_eq!(progress(partial, 1., 0.14), 1.);
        assert_eq!(progress(1., 0., 0.16), 0.);
    }
}
