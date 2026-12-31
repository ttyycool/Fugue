//! Chronological assistant segments. The row's answer is kept separate from
//! tool details so a handoff or Copy never includes command output.
use super::*;
use crate::terminal::transcript::steps::{Change, Kind, Step, Tool};
use unicode_segmentation::UnicodeSegmentation;

#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
enum Fold {
    Middle,
    Detail,
    Diff(usize),
}
#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
struct Key {
    child: bool,
    row: usize,
    step: usize,
    fold: Fold,
}
impl Key {
    fn origin(self) -> Origin {
        if self.child {
            Origin::Subagent(self.row)
        } else {
            Origin::Reply(self.row)
        }
    }
    fn part(self, fold: Fold) -> Self {
        Self { fold, ..self }
    }
}
#[derive(Default)]
struct Detail {
    blocks: Range<usize>,
    pieces: Range<usize>,
    command: Option<usize>,
    output: Option<usize>,
    title: String,
    edit: bool,
}
// Only a collapse requested below the fold needs to know where it starts.
#[derive(Clone, Default)]
struct FoldTop(std::rc::Rc<std::cell::Cell<Option<Pixels>>>);
impl FoldTop {
    fn track(&self, parent: gpui::Div, first: usize) -> gpui::Div {
        let top = self.0.clone();
        parent.on_children_prepainted(move |rows, _, _| top.set(rows.get(first).map(|b| b.top())))
    }
}
#[derive(Debug, PartialEq, Eq)]
enum Segment {
    Text(Range<usize>, bool),
    Work(Range<usize>),
}
#[derive(Default)]
struct Layout {
    parts: Vec<Segment>,
    details: Vec<Detail>,
    measured: paging::Segments,
}
#[derive(Default)]
pub(super) struct Log {
    pub(super) child: bool,
    rows: Vec<Layout>,
    toggled: HashSet<Key>,
    fade: HashMap<Key, (Instant, f32)>,
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    buttons: std::rc::Rc<std::cell::RefCell<HashMap<Key, gpui::Bounds<Pixels>>>>,
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    thought_end: std::rc::Rc<std::cell::Cell<Option<gpui::Bounds<Pixels>>>>,
}
fn preview(text: &str) -> String {
    let mut out = String::new();
    for line in text.lines() {
        let line = line.trim_start();
        if line.starts_with("\x60\x60\x60") {
            continue;
        }
        let line = line.trim_start_matches(['#', '>']);
        let s = ["- ", "* ", "+ "]
            .iter()
            .find_map(|p| line.strip_prefix(p))
            .unwrap_or(line);
        out.push_str(s);
        out.push(' ');
    }
    out.replace("**", "")
        .replace("__", "")
        .replace('\x60', "")
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .graphemes(true)
        .take(600)
        .collect()
}
fn tool_name(name: &str) -> String {
    match name {
        "run_command" => "Bash",
        "read_file" | "view_file" => "Read",
        "write_file" | "write_to_file" => "Create",
        "edit_file" | "replace_file_content" | "multi_replace_file_content" | "MultiEdit" => "Edit",
        "grep_search" | "find_by_name" => "Search",
        "TodoWrite" => "Todo",
        "Task" => "Agent",
        name if name.starts_with("mcp__") => return name[5..].replacen("__", " · ", 1),
        name => name,
    }
    .into()
}
fn file(t: &Tool) -> Option<&str> {
    if t.file_changes.len() > 1 {
        return None;
    }
    t.file_changes.first().map(|f| f.path.as_str()).or_else(|| {
        (matches!(
            t.name.as_str(),
            "Read"
                | "Edit"
                | "MultiEdit"
                | "Write"
                | "NotebookEdit"
                | "read_file"
                | "view_file"
                | "write_file"
                | "write_to_file"
                | "edit_file"
                | "replace_file_content"
                | "multi_replace_file_content"
        ) && !t.detail.contains('\n')
            && !t.detail.is_empty())
        .then_some(t.detail.as_str())
    })
}
fn literal(doc: &mut Document, text: &str) -> usize {
    let n = doc.pieces.len();
    doc.pieces.push(Piece::dialog(text));
    n
}
impl Layout {
    fn parse(msg: &Message, doc: &mut Document) -> Self {
        if !msg.dialogue() {
            if !matches!(msg.role, Role::Notice) {
                doc.pieces.push(Piece::plain(&msg.text));
                if let Role::Command(Some(output)) = &msg.role {
                    doc.pieces.push(Piece::plain(output));
                }
            }
            return Self::default();
        }
        let Some(seq) = msg.sequence() else {
            let text = msg.bubble_text();
            if !text.is_empty() || msg.images.is_empty() {
                *doc = Document::parse(&text, msg.is_user());
            }
            return Self {
                parts: vec![Segment::Text(0..doc.blocks.len(), false)],
                ..Default::default()
            };
        };
        let mut log = Self::default();
        log.append(&seq.steps, doc);
        log
    }

    // Markdown fences stop at step boundaries. Keep the parsed blocks, ANSI
    // output, and piece indices of every unchanged step of a streaming turn.
    fn revise(&mut self, common: usize, steps: &[Step], doc: &mut Document) {
        if let Some(detail) = self.details.get(common) {
            doc.blocks.truncate(detail.blocks.start);
            doc.pieces.truncate(detail.pieces.start);
        }
        self.details.truncate(common);
        let mut step = 0;
        self.parts.retain_mut(|part| {
            if step >= common {
                return false;
            }
            match part {
                Segment::Text(..) => step += 1,
                Segment::Work(run) => {
                    run.end = run.end.min(common);
                    step = run.end;
                }
            }
            true
        });
        // The last work group may have shrunk or may absorb the next step.
        let work = matches!(self.parts.last(), Some(Segment::Work(_)));
        self.measured.truncate(self.parts.len() - usize::from(work));
        self.append(steps, doc);
    }

    fn append(&mut self, steps: &[Step], doc: &mut Document) {
        for (i, s) in steps.iter().enumerate().skip(self.details.len()) {
            let mut d = Detail::default();
            let start = doc.pieces.len();
            let block = doc.blocks.len();
            d.blocks = block..block;
            match &s.kind {
                Kind::Text(text) | Kind::Commentary(text) => {
                    d.blocks = doc.append(text);
                    d.pieces = start..doc.pieces.len();
                    self.parts.push(Segment::Text(
                        d.blocks.clone(),
                        matches!(s.kind, Kind::Commentary(_)),
                    ));
                    self.details.push(d);
                    continue;
                }
                Kind::Thought(text) => {
                    d.title = preview(text);
                    d.blocks = doc.append(text);
                }
                Kind::Tool(t) => {
                    d.title = tool_name(&t.name);
                    d.edit = !t.file_changes.is_empty();
                    let long = file(t).is_none()
                        && (t.detail.contains('\n')
                            || t.detail.graphemes(true).take(73).count() > 72);
                    if long || d.title == "Bash" && t.output.is_some() {
                        d.command = Some(literal(doc, &t.detail))
                    }
                    if let Some(out) = &t.output {
                        d.output = Some(doc.pieces.len());
                        doc.pieces.push(markdown::ansi::output(out));
                    }
                }
            }
            d.pieces = start..doc.pieces.len();
            self.details.push(d);
            if let Some(Segment::Work(r)) = self.parts.last_mut() {
                r.end = i + 1
            } else {
                self.parts.push(Segment::Work(i..i + 1))
            }
        }
    }
}
fn folded(len: usize) -> usize {
    if len >= 8 {
        len - 5
    } else {
        0
    }
}
impl Log {
    pub(super) fn insert(&mut self, at: usize, messages: &[Message], docs: &mut Vec<Document>) {
        let (layouts, documents): (Vec<_>, Vec<_>) = messages
            .iter()
            .map(|m| {
                let mut doc = Document::default();
                (Layout::parse(m, &mut doc), doc)
            })
            .unzip();
        docs.splice(at..at, documents);
        self.rows.splice(at..at, layouts);
        self.toggled = self
            .toggled
            .drain()
            .map(|mut k| {
                if k.row >= at {
                    k.row += messages.len()
                }
                k
            })
            .collect();
        self.fade.clear();
    }
    pub(super) fn update(
        &mut self,
        old: &[Message],
        new: &[Message],
        common: usize,
        docs: &mut Vec<Document>,
    ) {
        let same = |k: &Key| {
            if k.row < common {
                return true;
            }
            let (Some(a), Some(b)) = (
                old.get(k.row).and_then(Message::sequence),
                new.get(k.row).and_then(Message::sequence),
            ) else {
                return false;
            };
            !a.id.is_empty()
                && a.id == b.id
                && a.agent == b.agent
                && a.steps
                    .get(k.step)
                    .zip(b.steps.get(k.step))
                    .is_some_and(|(x, y)| {
                        x.id == y.id
                            && std::mem::discriminant(&x.kind) == std::mem::discriminant(&y.kind)
                    })
        };
        self.toggled.retain(same);
        self.fade
            .retain(|k, (start, _)| same(k) && start.elapsed().as_secs_f32() < 0.16);
        let mut kept = common;
        if let Some((a, b)) = old.get(common).and_then(Message::sequence)
            .zip(new.get(common).and_then(Message::sequence))
            .filter(|(a, b)| !a.id.is_empty() && a.id == b.id && a.agent == b.agent)
        {
            let shared = a.steps.iter().zip(&b.steps).take_while(|(x, y)| x == y).count();
            self.rows[common].revise(shared, &b.steps, &mut docs[common]);
            kept += 1;
        }
        self.rows.truncate(kept);
        docs.truncate(kept);
        for m in &new[kept..] {
            let mut doc = Document::default();
            self.rows.push(Layout::parse(m, &mut doc));
            docs.push(doc)
        }
    }
    fn expanded(&self, k: Key) -> bool {
        let edit = k.fold == Fold::Detail && self.rows[k.row].details[k.step].edit;
        self.toggled.contains(&k) != edit
    }
    pub(super) fn visible(&self, row: usize, piece: usize) -> bool {
        let Some(layout) = self.rows.get(row) else {
            return true;
        };
        for part in &layout.parts {
            if let Segment::Work(run) = part {
                let key = Key {
                    child: self.child,
                    row,
                    step: run.start,
                    fold: Fold::Middle,
                };
                for step in run.clone() {
                    if layout.details[step].pieces.contains(&piece) {
                        if folded(run.len()) > 0
                            && step >= run.start + 3
                            && step < run.end - 2
                            && !self.expanded(key)
                        {
                            return false;
                        }
                        return self.expanded(Key {
                            child: self.child,
                            row,
                            step,
                            fold: Fold::Detail,
                        });
                    }
                }
            }
        }
        true
    }
    fn opacity(&self, key: Key, motion: Motion, w: &mut Window) -> f32 {
        let (alpha, fading) = self.faded(key, motion);
        if fading {
            w.request_animation_frame();
        }
        alpha
    }
    /// The opacity now and whether it is still changing, for event handlers too: an animation
    /// frame can only be requested while drawing.
    fn faded(&self, key: Key, motion: Motion) -> (f32, bool) {
        let end = if self.expanded(key) { 1. } else { 0. };
        if let Some(&(when, from)) = self.fade.get(&key) {
            let t = when.elapsed().as_secs_f32() / 0.16;
            if t < 1. && motion != Motion::Off && !crate::config::reduce_motion() {
                return (from + (end - from) * Motion::ease_in_out(t), true);
            }
        }
        (end, false)
    }
}
fn duration(ms: u64) -> String {
    if ms >= 60_000 {
        format!("{}m{}s", ms / 60_000, ms / 1000 % 60)
    } else if ms >= 1000 {
        format!("{:.1}s", ms as f64 / 1000.)
    } else {
        format!("{ms}ms")
    }
}
fn red(c: Paint) -> Hsla {
    rgb(if c.dark { 0xf87171 } else { 0xdc2626 }).into()
}
fn mono(size: f32) -> gpui::Div {
    div()
        .font_family("Consolas")
        .text_size(px(size))
        .line_height(px(16.))
}
fn column() -> gpui::Div {
    div().w_full().flex().flex_col().flex_shrink_0()
}
fn card(c: Paint) -> gpui::Div {
    column()
        .rounded(px(8.))
        .border_1()
        .border_color(c.border)
        .overflow_hidden()
        .bg(c.code)
}
pub(in crate::workspace_view::deck) fn icon(name: &str, color: Hsla) -> gpui::AnyElement {
    let shape = match name {
        "Thought" => "brain",
        "Bash" | "Shell" | "Command" => "shell",
        "Read" => "page",
        "Edit" | "Write" | "Create" => "edit",
        "Search" | "Grep" | "Glob" => {
            return crate::chrome::toolbar::sized_glyph("palette-search", color, false, 12.)
                .into_any_element()
        }
        "Todo" | "Plan" => return plan::checklist_icon(color).into_any_element(),
        "Agent" => "star",
        "WebSearch" | "WebFetch" => "web",
        _ => "other",
    };
    gpui::canvas(
        |_, _, _| (),
        move |b, _, w, _| {
            let mut path = gpui::PathBuilder::stroke(px(1.05));
            let p = |x, y| b.origin + gpui::point(px(x), px(y));
            let line = |path: &mut gpui::PathBuilder, points: &[(f32, f32)]| {
                path.move_to(p(points[0].0, points[0].1));
                for &(x, y) in &points[1..] {
                    path.line_to(p(x, y));
                }
            };
            match shape {
                "shell" => {
                    line(&mut path, &[(1., 1.8), (11., 1.8), (11., 10.2), (1., 10.2)]);
                    path.close();
                    line(&mut path, &[(2.7, 4.), (4.8, 6.), (2.7, 8.)]);
                    line(&mut path, &[(5.9, 8.), (9., 8.)]);
                }
                "brain" => {
                    for dir in [-1., 1.] {
                        let at = |x: f32, y| p(6. + dir * x, y);
                        path.move_to(at(0., 2.2));
                        path.curve_to(at(2.85, 2.6), at(1.6, -0.6));
                        path.curve_to(at(4.45, 5.), at(4.8, 2.95));
                        path.curve_to(at(4.2, 8.4), at(6.2, 6.6));
                        path.curve_to(at(2.15, 10.35), at(4.2, 10.6));
                        path.curve_to(at(0., 9.5), at(0.6, 11.5));
                        path.move_to(at(0., 5.15));
                        path.curve_to(at(2., 3.9), at(1.8, 5.6));
                        path.move_to(at(4.2, 8.4));
                        path.curve_to(at(2., 7.3), at(2., 8.6));
                    }
                    line(&mut path, &[(6., 2.), (6., 9.7)]);
                }
                "edit" => {
                    line(
                        &mut path,
                        &[(1., 10.), (1.8, 7.5), (8.25, 1.), (10.5, 3.25), (4., 9.7)],
                    );
                    path.close();
                    line(&mut path, &[(6.9, 2.35), (9.1, 4.55)]);
                    line(&mut path, &[(5.6, 10.6), (11.4, 10.6)]);
                }
                "page" => {
                    line(
                        &mut path,
                        &[(2., 1.), (7., 1.), (10., 4.), (10., 11.), (2., 11.)],
                    );
                    path.close();
                    line(&mut path, &[(7., 1.), (7., 4.), (10., 4.)]);
                    for y in [6., 8.] {
                        line(&mut path, &[(4., y), (8., y)]);
                    }
                }
                "web" => {
                    for size in [1.9, 4.9] {
                        path.move_to(p(6., 1.1));
                        for (x, y, v) in [
                            (size, 6., 1.1),
                            (0., 10.9, 10.9),
                            (-size, 6., 10.9),
                            (0., 1.1, 1.1),
                        ] {
                            let edge = if x == 0. {
                                if y > 6. {
                                    size
                                } else {
                                    -size
                                }
                            } else {
                                x
                            };
                            path.curve_to(p(6. + x, y), p(6. + edge, v));
                        }
                    }
                    line(&mut path, &[(1., 6.), (11., 6.)]);
                }
                "star" => {
                    line(
                        &mut path,
                        &[
                            (5., 1.),
                            (6.3, 5.),
                            (10., 6.),
                            (6.3, 7.),
                            (5., 11.),
                            (3.7, 7.),
                            (0.5, 6.),
                            (3.7, 5.),
                        ],
                    );
                    path.close();
                    line(&mut path, &[(9.5, 0.4), (9.5, 3.7)]);
                    line(&mut path, &[(7.8, 2.), (11.2, 2.)]);
                }
                _ => {
                    line(&mut path, &[(1., 3.), (4., 6.), (1., 9.)]);
                    line(&mut path, &[(11., 3.), (8., 6.), (11., 9.)]);
                }
            }
            if let Ok(path) = path.build() {
                w.paint_path(path, color)
            }
        },
    )
    .size(px(12.))
    .into_any_element()
}

impl Agents {
    fn fold_work(
        &mut self,
        k: Key,
        fold: Option<&FoldTop>,
        cx: &mut Context<Self>,
    ) {
        let motion = self.motion;
        if k.origin()
            .get(self)
            .0
            .work
            .rows
            .get(k.row)
            .and_then(|l| l.details.get(k.step))
            .is_none()
        {
            return;
        }
        if !k.child {
            self.keep_row(k.row, fold.and_then(|f| f.0.get()), cx);
        }
        let animate = k.fold == Fold::Detail && fold.is_none();
        let t = k.origin().state(self);
        let (from, _) = t.work.faded(k, motion);
        if !t.work.toggled.remove(&k) {
            t.work.toggled.insert(k);
        }
        if animate {
            t.work.fade.insert(k, (Instant::now(), from));
        } else {
            t.work.fade.remove(&k);
        }
        t.clear();
        cx.notify()
    }
    fn work_target(
        &self,
        k: Key,
        fold: Option<FoldTop>,
        cx: &mut Context<Self>,
    ) -> gpui::Stateful<gpui::Div> {
        let target = div()
            .id(gpui::ElementId::Name(format!("deck-work-{k:?}").into()))
            .relative()
            .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation())
            .on_click(cx.listener(move |v, _, _, cx| {
                cx.stop_propagation();
                v.fold_work(k, fold.as_ref(), cx)
            }));
        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
        let target = {
            let map = k.origin().get(self).0.work.buttons.clone();
            target.child(
                gpui::canvas(
                    |_, _, _| (),
                    move |b, _, _, _| {
                        map.borrow_mut().insert(k, b);
                    },
                )
                .absolute()
                .inset_0(),
            )
        };
        target
    }
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn work_point(
        &self,
        step: usize,
        middle: bool,
    ) -> Option<(bool, f32, f32)> {
        let log = &self.thread.timeline.work;
        let k = Key {
            child: false,
            row: 1,
            step,
            fold: if middle { Fold::Middle } else { Fold::Detail },
        };
        let b = *log.buttons.borrow().get(&k)?;
        Some((
            log.expanded(k),
            f32::from(b.origin.x) + 6.,
            f32::from(b.center().y),
        ))
    }

    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn reader_fold_case(
        &mut self,
        case: &str,
        cx: &mut Context<Self>,
    ) {
        use crate::terminal::transcript::steps::{Hunk, Sequence};
        self.reader_fixture(14, "", cx);
        let mut messages = self.thread.messages.clone();
        let mut kinds = match case {
            "thought" => vec![Kind::Thought(
                (1..=32)
                    .map(|n| format!("第 {n} 步，核对当前窗口的可见范围和滚动位置。"))
                    .collect::<Vec<_>>()
                    .join(
                        "

",
                    ),
            )],
            "burst" => (1..=42)
                .map(|n| {
                    Kind::Tool(Box::new(Tool {
                        name: "Read".into(),
                        detail: format!("src/layout/row_{n}.rs"),
                        ..Default::default()
                    }))
                })
                .collect(),
            "diff" => vec![Kind::Tool(Box::new(Tool {
                name: "Edit".into(),
                detail: "src/placement.rs".into(),
                file_changes: vec![Change {
                    path: "src/placement.rs".into(),
                    additions: 64,
                    omitted_lines: 7,
                    hunks: vec![Hunk {
                        old_start: Some(1),
                        new_start: Some(1),
                        lines: (1..=64)
                            .map(|n| format!("+    view.place_row({n});"))
                            .collect(),
                    }],
                    ..Default::default()
                }],
                ..Default::default()
            }))],
            _ => unreachable!(),
        };
        let text = "已检查对话中的每一行。

展开内容时保留当前位置。收起后继续阅读下方的回复。"
            .to_string();
        kinds.push(Kind::Text(text.clone()));
        let seq = Sequence {
            id: case.into(),
            agent: "codex".into(),
            steps: kinds
                .into_iter()
                .enumerate()
                .map(|(i, kind)| Step {
                    id: i.to_string(),
                    kind,
                })
                .collect(),
        };
        messages.push(Message {
            id: case.into(),
            role: Role::Assistant(Some(Arc::new(seq))),
            text,
            images: vec![],
        });
        self.refresh_prompts(Some(messages));
        self.thread.follow_latest();
        cx.notify();
    }
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn reader_fold_point(
        &self,
        case: &str,
        end: bool,
    ) -> (bool, f32, f32, f32) {
        let log = &self.thread.timeline.work;
        let key = Key {
            child: false,
            row: 14,
            step: 0,
            fold: match case {
                "thought" => Fold::Detail,
                "burst" => Fold::Middle,
                "diff" => Fold::Diff(0),
                _ => unreachable!(),
            },
        };
        let open = log.expanded(key);
        let b = if case == "thought" && end {
            log.thought_end.get().unwrap()
        } else {
            log.buttons.borrow()[&key]
        };
        (
            open,
            b.center().x.into(),
            b.center().y.into(),
            (-self.thread.scroll.offset().y).into(),
        )
    }

    pub(super) fn segment_layout(&self, row: usize) -> (gpui::Div, Vec<Option<f32>>) {
        let layout = &self.thread.timeline.work.rows[row];
        layout.measured.prepare(&self.thread, row, layout.parts.len())
    }

    pub(super) fn assistant_segments(
        &self,
        origin: Origin,
        reuse: &[Option<f32>],
        c: Paint,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> Vec<gpui::AnyElement> {
        let (t, row) = origin.get(self);
        let child = matches!(origin, Origin::Subagent(_));
        let messages = if child {
            &self.thread.child.view.messages
        } else {
            &self.thread.messages
        };
        let parts = &t.work.rows[row].parts;
        let mut result = Vec::new();
        for (i, part) in parts.iter().enumerate() {
            if let Some(Some(height)) = reuse.get(i) {
                result.push(div().w_full().h(px(*height)).flex_shrink_0().into_any_element());
                continue;
            }
            match part {
                Segment::Text(blocks, comment) => {
                    let mut body = column().gap(px(10.));
                    for b in &t.docs[row].blocks[blocks.clone()] {
                        body = body.child(self.block(origin, b, c, w, cx))
                    }
                    if *comment {
                        body = body.relative().pl(px(10.)).opacity(0.84).child(
                            div()
                                .absolute()
                                .left_0()
                                .top(px(3.))
                                .bottom(px(3.))
                                .w(px(2.))
                                .rounded_full()
                                .bg(c.p.ink.opacity(0.22)),
                        )
                    }
                    result.push(body.into_any_element());
                }
                Segment::Work(run) => {
                    let msg = &messages[row];
                    let seq = msg.sequence().unwrap();
                    let active = i + 1 == parts.len()
                        && row + 1 == messages.len()
                        && msg.text.is_empty()
                        && if child {
                            self.thread.child.view.running
                        } else {
                            self.thread.progress.own_turn()
                        };
                    let group = Key {
                        child,
                        row,
                        step: run.start,
                        fold: Fold::Middle,
                    };
                    let full = t.work.expanded(group);
                    let hidden = folded(run.len());
                    let guide = if active {
                        c.accent.opacity(0.5)
                    } else {
                        c.p.ink.opacity(0.14)
                    };
                    let mut group_view = column()
                        .relative()
                        .pl(px(14.))
                        .py(px(3.))
                        .gap(px(4.))
                        .child(
                            div()
                                .absolute()
                                .left(px(5.))
                                .top(px(3.))
                                .bottom(px(3.))
                                .w(px(1.5))
                                .rounded_full()
                                .bg(guide),
                        );
                    let fold = (full && hidden > 0).then(FoldTop::default);
                    if let Some(fold) = &fold {
                        // Guide and three visible steps precede the first hidden step.
                        group_view = fold.track(group_view, 4);
                    }
                    for j in run.clone() {
                        if hidden > 0 {
                            if j == run.end - 2 {
                                let title = match (full, c.zh) {
                                    (false, true) => format!("展开其余 {hidden} 步"),
                                    (true, true) => format!("收起中间 {hidden} 步"),
                                    (false, false) => format!("Show {hidden} more steps"),
                                    _ => format!("Collapse {hidden} steps"),
                                };
                                let button = self
                                    .work_target(group, fold.clone(), cx)
                                    .flex()
                                    .items_center()
                                    .gap(px(6.))
                                    .text_color(c.accent)
                                    .text_size(px(11.2))
                                    .line_height(px(15.))
                                    .py(px(2.))
                                    .font_weight(FontWeight::MEDIUM)
                                    .child(
                                        div()
                                            .size(px(11.))
                                            .border_1()
                                            .border_color(c.accent)
                                            .rounded_full()
                                            .flex()
                                            .items_center()
                                            .justify_center()
                                            .when_else(
                                                full,
                                                |s| s.child(crate::chrome::chevron("up", 5.)),
                                                |s| {
                                                    s.child(div().flex().gap(px(1.)).children(
                                                        (0..3).map(|_| {
                                                            div()
                                                                .size(px(1.5))
                                                                .rounded_full()
                                                                .bg(c.accent)
                                                        }),
                                                    ))
                                                },
                                            ),
                                    )
                                    .child(title);
                                group_view = group_view.child(div().flex().child(button));
                            }
                            if !full && j >= run.start + 3 && j < run.end - 2 {
                                continue;
                            }
                        }
                        let key = Key {
                            child,
                            row,
                            step: j,
                            fold: Fold::Detail,
                        };
                        group_view = group_view.child(self.work_row(
                            key,
                            &seq.steps[j],
                            active && j + 1 == run.end,
                            c,
                            w,
                            cx,
                        ));
                    }
                    // Only the main conversation records cross-row drag targets.
                    result.push(
                        group_view
                            .when(!child, |v| v.child(t.tracker.barrier()))
                            .into_any_element(),
                    );
                }
            }
        }
        result
    }
    fn work_row(
        &self,
        k: Key,
        step: &Step,
        active: bool,
        c: Paint,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> gpui::Div {
        let t = k.origin().get(self).0;
        let d = &t.work.rows[k.row].details[k.step];
        let open = t.work.expanded(k);
        let mut header = div()
            .w_full()
            .flex()
            .gap(px(7.))
            .items_center()
            .text_color(c.p.muted)
            .text_size(px(12.))
            .line_height(px(16.))
            .py(px(2.5));
        let symbol = |name: &str, ink| {
            div()
                .w(px(14.))
                .flex_shrink_0()
                .flex()
                .justify_center()
                .items_center()
                .child(icon(name, ink))
        };
        let expandable = match &step.kind {
            Kind::Thought(_) => {
                let text = match (open, active, c.zh) {
                    (false, _, _) => d.title.clone(),
                    (_, true, true) => "正在思考".into(),
                    (_, _, true) => "思考".into(),
                    (_, true, false) => "Thinking…".into(),
                    _ => "Thinking".into(),
                };
                header = header
                    .child(symbol(
                        "Thought",
                        if active { c.accent } else { c.p.tertiary() },
                    ))
                    .child(
                        div()
                            .flex_1()
                            .min_w_0()
                            .truncate()
                            .when(open, |s| s.font_weight(FontWeight::SEMIBOLD))
                            .child(text),
                    );
                true
            }
            Kind::Tool(tool) => {
                let ink = if tool.is_error == Some(true) {
                    red(c)
                } else {
                    c.p.tertiary()
                };
                header = header.child(symbol(&d.title, ink)).child(
                    div()
                        .flex_shrink_0()
                        .font_weight(FontWeight::SEMIBOLD)
                        .child(d.title.clone()),
                );
                let path = file(tool);
                let dest = if let Some(path) = path {
                    let base = self
                        .current()
                        .map(|r| r.directory.as_str())
                        .unwrap_or_default();
                    let normalized = path.replace('\\', "/");
                    let prefix = format!("{}/", base.replace('\\', "/").trim_end_matches('/'));
                    markdown::link(
                        normalized.strip_prefix(&prefix).unwrap_or(&normalized),
                        true,
                    )
                    .filter(|l| matches!(l, Link::File { .. }))
                } else {
                    markdown::link(&tool.detail, false).filter(|l| matches!(l, Link::Web(_)))
                };
                let mut subject = mono(11.5).min_w_0().text_color(c.p.tertiary()).truncate();
                if tool.file_changes.len() > 1 {
                    let count = tool.file_changes.len();
                    subject = subject.child(if c.zh {
                        format!("{count} 个文件")
                    } else {
                        format!("{count} files")
                    });
                } else if let Some(path) = path {
                    let (dir, name) = path.rsplit_once(['\\', '/']).unwrap_or(("", path));
                    subject = subject
                        .flex()
                        .items_center()
                        .gap(px(5.))
                        .child(
                            div()
                                .text_color(c.p.muted)
                                .font_weight(FontWeight::MEDIUM)
                                .truncate()
                                .child(name.to_owned()),
                        )
                        .child(
                            div()
                                .min_w_0()
                                .text_size(px(10.5))
                                .truncate()
                                .child(dir.to_owned()),
                        );
                } else {
                    subject = subject.child(tool.detail.replace('\n', " "));
                }
                if let Some(link) = dest {
                    let menu = link.clone();
                    header = header.child(
                        subject
                            .id(gpui::ElementId::Name(format!("deck-subject-{k:?}").into()))
                            .cursor_pointer()
                            .capture_any_mouse_down(cx.listener(move |v, e: &MouseDownEvent, _, cx| {
                                if links::context_click(e) {
                                    cx.stop_propagation();
                                    v.open_link_menu(menu.clone(), e, cx);
                                }
                            }))
                            .on_click(cx.listener(move |v, _, w, cx| {
                                cx.stop_propagation();
                                v.follow_link(link.clone(), w.modifiers().platform, cx)
                            })),
                    );
                } else if !tool.detail.is_empty() || !tool.file_changes.is_empty() {
                    header = header.child(subject)
                }
                if let Some(summary) = &tool.result_summary {
                    header = header.child(
                        mono(10.5)
                            .truncate()
                            .text_color(c.p.tertiary())
                            .child(summary.clone()),
                    )
                }
                let (add, del) = tool
                    .file_changes
                    .iter()
                    .fold((0usize, 0usize), |(a, b), f| {
                        (a.saturating_add(f.additions), b.saturating_add(f.deletions))
                    });
                if add > 0 {
                    header = header.child(
                        mono(10.5)
                            .flex_shrink_0()
                            .text_color(c.green)
                            .child(format!("+{add}")),
                    )
                }
                if del > 0 {
                    header = header.child(
                        mono(10.5)
                            .flex_shrink_0()
                            .text_color(red(c))
                            .child(format!("−{del}")),
                    )
                }
                header = header.child(div().flex_1().min_w(px(4.)));
                if let Some(ms) = tool.duration_ms.filter(|v| *v > 0) {
                    header = header.child(
                        mono(10.)
                            .flex_shrink_0()
                            .text_color(c.p.tertiary())
                            .child(duration(ms)),
                    )
                }
                if tool.exit_code.is_some() || tool.is_error == Some(true) {
                    let color = if tool.exit_code == Some(0) {
                        c.green
                    } else {
                        red(c)
                    };
                    let label = tool
                        .exit_code
                        .map(|n| format!("exit {n}"))
                        .unwrap_or_else(|| if c.zh { "失败" } else { "Failed" }.into());
                    header = header.child(
                        mono(10.)
                            .flex_shrink_0()
                            .px(px(5.))
                            .py(px(1.5))
                            .line_height(px(12.))
                            .rounded_full()
                            .bg(color.opacity(0.12))
                            .text_color(color)
                            .child(label),
                    )
                }
                if let Some(log) = tool
                    .subagent_log
                    .as_deref()
                    .and_then(|log| self.subagent_path(log))
                {
                    let title = tool.detail.clone();
                    header = header.child(
                        div()
                            .id(gpui::ElementId::Name(format!("open-agent-{k:?}").into()))
                            .px(px(6.))
                            .rounded(px(4.))
                            .cursor_pointer()
                            .text_color(c.accent)
                            .hover(move |s| s.bg(c.p.hover))
                            .child(if c.zh { "查看过程" } else { "View steps" })
                            .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation())
                            .on_click(cx.listener(move |v, _, _, cx| {
                                cx.stop_propagation();
                                v.open_subagent(log.clone(), title.clone(), cx)
                            })),
                    );
                }
                d.edit || !tool.todos.is_empty() || d.command.is_some() || d.output.is_some()
            }
            _ => unreachable!(),
        };
        if !expandable {
            return header;
        }
        header = header.child(div().text_color(c.p.tertiary()).flex_shrink_0().child(
            crate::chrome::chevron(if open { "down" } else { "right" }, 8.),
        ));
        let mut view = column()
            .gap(px(5.))
            .child(self.work_target(k, None, cx).child(header));
        let alpha = t.work.opacity(k, self.motion, w);
        if alpha <= 0. {
            return view;
        }
        let origin = k.origin();
        let mut body = column().relative().pl(px(21.)).gap(px(6.)).opacity(alpha);
        if let Kind::Thought(text) = &step.kind {
            for block in &t.docs[k.row].blocks[d.blocks.clone()] {
                body = body.child(self.block(origin, block, c, w, cx))
            }
            if text.graphemes(true).take(601).count() > 600 || text.matches('\n').count() >= 8 {
                let fold = FoldTop::default();
                view = fold.track(view, 1);
                let footer = div()
                    .id(gpui::ElementId::Name(format!("work-end-{k:?}").into()))
                    .relative()
                    .text_size(px(10.5))
                    .line_height(px(14.))
                    .font_weight(FontWeight::MEDIUM)
                    .text_color(c.accent)
                    .child(if c.zh { "收起" } else { "Collapse" })
                    .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation())
                    .on_click(cx.listener(move |v, _, _, cx| {
                        cx.stop_propagation();
                        v.fold_work(k, Some(&fold), cx);
                    }));
                #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
                let footer = {
                    let end = t.work.thought_end.clone();
                    footer.child(
                        gpui::canvas(|_, _, _| (), move |b, _, _, _| end.set(Some(b)))
                            .absolute()
                            .inset_0(),
                    )
                };
                let footer = div().flex().w_full().justify_end().child(footer);
                body = body.child(super::super::transition::layer(footer, open));
            }
        }
        if let Kind::Tool(tool) = &step.kind {
            body = body.child(
                div()
                    .absolute()
                    .left(px(6.5))
                    .w(px(1.))
                    .top(px(1.))
                    .bottom(px(1.))
                    .bg(c.border),
            );
            if !tool.todos.is_empty() {
                let mut list = card(c)
                    .px(px(10.))
                    .py(px(8.))
                    .gap(px(4.))
                    .text_size(px(12.))
                    .line_height(px(16.));
                for todo in &tool.todos {
                    let (symbol, ink) = match todo.status.as_str() {
                        "completed" => ("✓", c.green),
                        "in_progress" => ("◉", c.accent),
                        _ => ("○", c.p.tertiary()),
                    };
                    list = list.child(
                        div()
                            .flex()
                            .gap(px(7.))
                            .text_color(c.p.muted)
                            .child(div().text_color(ink).child(symbol))
                            .child(
                                div()
                                    .when(todo.status == "completed", |s| {
                                        s.text_color(c.p.tertiary()).line_through()
                                    })
                                    .when(todo.status == "in_progress", |s| {
                                        s.font_weight(FontWeight::MEDIUM)
                                    })
                                    .child(todo.text.clone()),
                            ),
                    );
                }
                body = body.child(list)
            }
            for (i, file) in tool.file_changes.iter().enumerate() {
                body = body.child(self.work_diff(
                    k.part(Fold::Diff(i)),
                    file,
                    tool.file_changes.len() > 1,
                    c,
                    cx,
                ))
            }
            let mut panel = card(c)
                .font_family("Consolas")
                .text_size(px(11.3))
                .line_height(px(16.))
                .when(tool.is_error == Some(true), |s| {
                    s.border_color(red(c).opacity(0.45))
                });
            if let Some(n) = d.command {
                let command = self.rich_text(origin, n, c, cx);
                if d.title == "Bash" {
                    panel = panel.child(
                        div()
                            .flex()
                            .px(px(10.))
                            .py(px(8.))
                            .gap(px(6.))
                            .text_color(c.p.muted)
                            .child(div().text_color(c.p.tertiary()).child("$"))
                            .child(command),
                    )
                } else {
                    body = body.child(mono(11.5).text_color(c.p.muted).child(command))
                }
            }
            if let Some(n) = d.output {
                panel = panel.child(
                    div()
                        .px(px(10.))
                        .py(px(8.))
                        .when(d.title == "Bash", |s| s.border_t_1().border_color(c.border))
                        .child(self.rich_text(origin, n, c, cx)),
                );
            }
            if d.output.is_some() || d.command.is_some() && d.title == "Bash" {
                body = body.child(panel)
            }
        }
        view.child(super::super::transition::layer(body, open))
    }

    fn work_diff(
        &self,
        key: Key,
        file: &Change,
        show_name: bool,
        c: Paint,
        cx: &mut Context<Self>,
    ) -> gpui::Div {
        let mut panel = card(c)
            .font_family("Consolas")
            .text_size(px(11.))
            .line_height(px(16.));
        let lines = numbered(file);
        let full = key.origin().get(self).0.work.expanded(key);
        let n = if full {
            lines.len()
        } else {
            lines.len().min(PREVIEW)
        };
        if show_name {
            panel = panel.child(
                div()
                    .bg(c.header)
                    .px(px(9.))
                    .py(px(5.))
                    .truncate()
                    .child(file.path.clone()),
            )
        }
        let max = lines.iter().filter_map(|l| l.old.max(l.new)).max();
        let gutter = px(2. + 6.4 * max.unwrap_or(0).to_string().len().max(2) as f32);
        let all = lines.len();
        for line in lines.into_iter().take(n) {
            if line.mark == '@' {
                panel = panel.child(
                    mono(10.5)
                        .text_color(c.accent.opacity(0.8))
                        .px(px(8.))
                        .py(px(2.))
                        .bg(c.accent.opacity(0.06))
                        .child(line.text),
                );
                continue;
            }
            let (tint, fill) = match line.mark {
                '-' => (
                    red(c),
                    Some(if c.dark {
                        Hsla::from(rgb(0xef4444)).opacity(0.13)
                    } else {
                        red(c).opacity(0.09)
                    }),
                ),
                '+' => (
                    c.green,
                    Some(if c.dark {
                        Hsla::from(rgb(0x22c55e)).opacity(0.12)
                    } else {
                        c.green.opacity(0.09)
                    }),
                ),
                _ => (c.p.tertiary(), None),
            };
            let mut row = div()
                .flex()
                .items_start()
                .py(px(1.5))
                .line_height(px(14.))
                .when_some(fill, |s, bg| s.bg(bg));
            if max.is_some() {
                let mut numbers = div()
                    .flex()
                    .pr(px(4.))
                    .text_size(px(10.))
                    .text_color(c.p.tertiary().opacity(0.8))
                    .flex_shrink_0();
                for (width, num) in [(gutter, line.old), (gutter + px(4.), line.new)] {
                    numbers = numbers.child(
                        div()
                            .w(width)
                            .text_right()
                            .child(num.map(|n| n.to_string()).unwrap_or_default()),
                    );
                }
                row = row.child(numbers);
            } else {
                row = row.pl(px(4.))
            }
            panel = panel.child(
                row.child(
                    div()
                        .w(px(14.))
                        .text_center()
                        .flex_shrink_0()
                        .text_color(tint)
                        .font_weight(FontWeight::SEMIBOLD)
                        .child(line.mark.to_string()),
                )
                .child(
                    div()
                        .flex_1()
                        .min_w_0()
                        .pr(px(8.))
                        .text_size(px(11.2))
                        .when(fill.is_none(), |s| s.text_color(c.p.ink.opacity(0.78)))
                        .child(if line.text.is_empty() {
                            " ".into()
                        } else {
                            line.text
                        }),
                ),
            );
        }
        if all > PREVIEW {
            let fold = full.then(FoldTop::default);
            if let Some(fold) = &fold {
                panel = fold.track(panel, PREVIEW + usize::from(show_name));
            }
            let label = diff_label(c.zh, full, all, file.omitted_lines);
            panel = panel.child(
                self.work_target(key, fold, cx)
                    .flex()
                    .w_full()
                    .justify_center()
                    .items_center()
                    .gap(px(5.))
                    .text_size(px(10.8))
                    .line_height(px(14.))
                    .font_weight(FontWeight::MEDIUM)
                    .bg(c.header)
                    .text_color(c.accent)
                    .py(px(5.))
                    .child(crate::chrome::chevron(
                        if full { "up" } else { "down" },
                        8.5,
                    ))
                    .child(label),
            )
        } else if file.omitted_lines > 0 {
            panel = panel.child(
                div()
                    .text_color(c.p.tertiary())
                    .bg(c.header)
                    .text_center()
                    .text_size(px(10.8))
                    .py(px(5.))
                    .child(if c.zh {
                        format!("其余 {} 行未显示", file.omitted_lines)
                    } else {
                        format!("{} more lines not shown", file.omitted_lines)
                    }),
            );
        }
        panel
    }
}

const PREVIEW: usize = 14;
fn diff_label(zh: bool, full: bool, count: usize, omitted: usize) -> String {
    let remaining = count.saturating_sub(PREVIEW).saturating_add(omitted);
    match (full, zh) {
        (false, true) => format!("显示其余 {remaining} 行"),
        (false, false) => format!("Show {remaining} more lines"),
        (true, true) if omitted > 0 => format!("收起（其余 {omitted} 行未显示）"),
        (true, false) if omitted > 0 => format!("Collapse ({omitted} more lines not shown)"),
        (true, true) => "收起".into(),
        (true, false) => "Collapse".into(),
    }
}

struct Line {
    old: Option<i64>,
    new: Option<i64>,
    mark: char,
    text: String,
}
fn numbered(file: &Change) -> Vec<Line> {
    let mut rows = Vec::new();
    for (i, h) in file.hunks.iter().enumerate() {
        let (mut old, mut new) = (h.old_start, h.new_start);
        if i > 0 {
            rows.push(Line {
                old: None,
                new: None,
                mark: '@',
                text: if old.is_none() && new.is_none() {
                    "⋯".into()
                } else {
                    format!(
                        "@@ -{} +{} @@",
                        old.unwrap_or_default(),
                        new.unwrap_or_default()
                    )
                },
            })
        }
        for raw in &h.lines {
            let mut chars = raw.chars();
            let mark = chars.next().unwrap_or(' ');
            rows.push(Line {
                old: old.filter(|_| mark != '+'),
                new: new.filter(|_| mark != '-'),
                mark,
                text: chars.as_str().replace('\t', "    "),
            });
            if mark != '+' {
                old = old.map(|n| n.saturating_add(1))
            }
            if mark != '-' {
                new = new.map(|n| n.saturating_add(1))
            }
        }
    }
    rows
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn diff_footer_counts_hidden_lines_once_and_reports_server_omissions() {
        assert_eq!(diff_label(true, false, 40, 7), "显示其余 33 行");
        assert_eq!(diff_label(true, true, 40, 7), "收起（其余 7 行未显示）");
        assert_eq!(diff_label(false, true, 40, 0), "Collapse");
    }
    use crate::terminal::transcript::steps::{Hunk, Sequence};
    #[test]
    fn mac_preview_counts_and_times() {
        assert_eq!(
            preview("## **检查**\n- \x60file\x60\n\x60\x60\x60rs\n  __ok__\n\x60\x60\x60"),
            "检查 file ok"
        );
        assert_eq!([folded(7), folded(8), folded(9)], [0, 3, 4]);
        assert_eq!(duration(999), "999ms");
        assert_eq!(duration(1480), "1.5s");
        assert_eq!(duration(61000), "1m1s");
        assert_eq!(tool_name("mcp__repo__search__all"), "repo · search__all");
    }
    #[test]
    fn hunk_gutters_do_not_advance_on_the_opposite_side() {
        let change = Change {
            hunks: vec![
                Hunk {
                    old_start: Some(5),
                    new_start: Some(11),
                    lines: vec!["-old".into(), "+\tnew".into(), " same".into()],
                },
                Hunk::default(),
            ],
            ..Default::default()
        };
        let lines = numbered(&change);
        assert_eq!(
            lines.iter().map(|l| (l.old, l.new)).collect::<Vec<_>>(),
            [
                (Some(5), None),
                (None, Some(11)),
                (Some(6), Some(12)),
                (None, None)
            ]
        );
        assert_eq!(lines[1].text, "    new");
        assert_eq!(lines[3].text, "⋯");
    }
    #[test]
    fn fold_fade_can_be_read_outside_drawing() {
        let key = Key {
            child: false,
            row: 0,
            step: 0,
            fold: Fold::Middle,
        };
        let mut log = Log::default();
        assert_eq!(log.faded(key, Motion::Snappy), (0., false));
        log.toggled.insert(key);
        // Started in the future, the fade is still at its first frame.
        let start = Instant::now() + std::time::Duration::from_secs(60);
        log.fade.insert(key, (start, 0.25));
        if !crate::config::reduce_motion() {
            assert_eq!(log.faded(key, Motion::Snappy), (0.25, true));
        }
        assert_eq!(log.faded(key, Motion::Off), (1., false));
    }

    #[test]
    fn streaming_reuses_ansi_and_matches_a_fresh_parse_after_rewrites() {
        let mut layout = Layout::default();
        let mut doc = Document::default();
        let mut steps = Vec::new();
        for (index, kind) in [
            Kind::Commentary("Inspect".into()),
            Kind::Tool(Box::new(Tool {
                name: "Bash".into(),
                detail: "example".into(),
                output: Some("output".into()),
                ..Default::default()
            })),
            Kind::Thought("**note**".into()),
            Kind::Text("Done".into()),
        ].into_iter().enumerate() {
            steps.push(Step { id: index.to_string(), kind });
            layout.revise(index, &steps, &mut doc);
        }
        let output = doc.pieces[layout.details[1].output.unwrap()].text.as_ptr();
        for (common, replacement) in [
            (3, Some(Kind::Text("Updated".into()))),
            (2, None),
            (2, Some(Kind::Thought("A different note".into()))),
            (3, Some(Kind::Commentary("Check again".into()))),
            (2, Some(Kind::Text("Ready".into()))),
        ] {
            steps.truncate(common);
            if let Some(kind) = replacement {
                steps.push(Step { id: common.to_string(), kind });
            }
            layout.revise(common, &steps, &mut doc);
            assert_eq!(doc.pieces[layout.details[1].output.unwrap()].text.as_ptr(), output);
            let mut fresh = Layout::default();
            let mut expected = Document::default();
            fresh.append(&steps, &mut expected);
            assert_eq!(format!("{doc:?}"), format!("{expected:?}"));
            assert_eq!(layout.parts, fresh.parts);
        }
    }

    #[test]
    fn toggles_follow_streaming_ids_and_selection_ignores_hidden_output() {
        let msg = |id: &str, response: &str| {
            let kinds = [
                Kind::Commentary("Start".into()),
                Kind::Thought("**note**".into()),
                Kind::Tool(Box::new(Tool {
                    name: "Bash".into(),
                    detail: "run".into(),
                    output: Some("private".into()),
                    ..Default::default()
                })),
                Kind::Text(response.into()),
            ];
            Message {
                id: String::new(),
                images: Vec::new(),
                role: Role::Assistant(Some(Arc::new(Sequence {
                    id: id.into(),
                    agent: "Codex".into(),
                    steps: kinds
                        .into_iter()
                        .enumerate()
                        .map(|(i, kind)| Step {
                            id: i.to_string(),
                            kind,
                        })
                        .collect(),
                }))),
                text: response.into(),
            }
        };
        let a = [msg("a", "ok")];
        let b = [msg("a", "okay")];
        let mut t = Timeline::default();
        t.update(&[], &a);
        assert_eq!(t.work.rows[0].parts.len(), 3);
        let key = Key {
            child: false,
            row: 0,
            step: 1,
            fold: Fold::Detail,
        };
        t.work.toggled.insert(key);
        t.update(&a, &b);
        assert!(t.work.expanded(key));
        t.selection = Some((
            Cursor {
                row: 0,
                piece: 0,
                offset: 0,
            },
            Cursor {
                row: 0,
                piece: 4,
                offset: 4,
            },
        ));
        assert_eq!(
            t.selection_text(None).as_deref(),
            Some("Start\n\nnote\n\nokay")
        );
        t.update(&b, &[msg("another", "okay")]);
        assert!(!t.work.expanded(key));
    }
}
