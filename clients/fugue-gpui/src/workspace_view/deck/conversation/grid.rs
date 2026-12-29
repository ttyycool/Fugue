//! State owned by the rendered document, independent of transient element
//! indices. Code and tables can scroll sideways inside a vertical transcript.
use super::*;
use std::{cell::RefCell, rc::Rc};

#[derive(Default)]
struct Section {
    scroll: ScrollHandle,
    widths: Option<Rc<[f32]>>,
}

#[derive(Default)]
pub(super) struct Sections(RefCell<HashMap<(usize, usize), Section>>);

impl Sections {
    pub fn insert(&mut self, at: usize, count: usize) {
        let sections = self.0.get_mut();
        *sections = sections
            .drain()
            .map(|((row, piece), s)| {
                let shifted = if row >= at { row + count } else { row };
                ((shifted, piece), s)
            })
            .collect();
    }
    pub fn update(&mut self, common: usize, old: &[Message], new: &[Message]) {
        self.0.get_mut().retain(|(row, _), section| {
            if *row < common {
                return true;
            }
            // Streaming can add a wider cell. Preserve the scroll position of
            // the same answer but measure its new contents on the next draw.
            section.widths = None;
            old.get(*row)
                .zip(new.get(*row))
                .is_some_and(|(a, b)| !a.id.is_empty() && a.id == b.id)
        });
    }
    pub fn scroll(&self, row: usize, piece: usize) -> ScrollHandle {
        self.0
            .borrow_mut()
            .entry((row, piece))
            .or_default()
            .scroll
            .clone()
    }
    pub fn widths(&self, row: usize, rows: &[Vec<usize>], doc: &Document, w: &Window) -> Rc<[f32]> {
        let mut sections = self.0.borrow_mut();
        let section = sections.entry((row, rows[0][0])).or_default();
        section
            .widths
            .get_or_insert_with(|| {
                measure(rows, |header, i| cell_width(&doc.pieces[i], header, w)).into()
            })
            .clone()
    }
}

fn measure(rows: &[Vec<usize>], mut width: impl FnMut(bool, usize) -> f32) -> Vec<f32> {
    let mut columns = vec![0_f32; rows[0].len()];
    for (line, cells) in rows.iter().enumerate() {
        for (col, &piece) in cells.iter().enumerate() {
            // Eleven points of horizontal padding on either side. Leave
            // the divider inside the next cell without clipping its text.
            let padding = if col == 0 { 22. } else { 23. };
            columns[col] = columns[col].max(width(line == 0, piece).ceil() + padding);
        }
    }
    columns
}

fn cell_width(piece: &Piece, header: bool, w: &Window) -> f32 {
    if piece.text.is_empty() {
        return 0.;
    }
    let mut style = w.text_style();
    if header {
        style.font_weight = FontWeight::SEMIBOLD;
    }
    let mut runs = Vec::new();
    let mut pos = 0;
    for (range, mark) in &piece.styles {
        if range.start < pos || !matches!(mark, Mark::Strong | Mark::Em) {
            continue;
        }
        if range.start > pos {
            runs.push(style.to_run(range.start - pos));
        }
        let mut span = style.clone();
        if *mark == Mark::Strong {
            span.font_weight = FontWeight::SEMIBOLD;
        } else {
            span.font_style = gpui::FontStyle::Italic;
        }
        runs.push(span.to_run(range.len()));
        pos = range.end;
    }
    if pos < piece.text.len() {
        runs.push(style.to_run(piece.text.len() - pos));
    }
    w.text_system()
        .layout_line(
            &piece.text,
            px(if header { 12. } else { 12.2 }),
            &runs,
            None,
        )
        .width
        .into()
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl Agents {
    pub(in crate::workspace_view) fn reader_sections(&mut self, cx: &mut Context<Self>) {
        self.reader_fixture(14, "", cx);
        let mut messages = self.thread.messages.clone();
        let text=format!("## Review notes\n\n~~~Rust\nlet file = \"{}\";\nlet selected = view.active_row();\n~~~\n\n| 文件 | 说明 | 状态 |\n| --- | --- | --- |\n| {} | **Ready** for review | Done |\n| src/sidebar.rs | Change active tab | Open |\n\nEach section scrolls independently.", "workspace/".repeat(15), "documentation/".repeat(14));
        messages.push(Message {
            id: "wide-sections".into(),
            role: Role::Assistant(None),
            text,
            images: vec![],
        });
        self.refresh_prompts(Some(messages));
        self.thread.follow_latest();
        cx.notify();
    }
    pub(in crate::workspace_view) fn section_probe(
        &self,
        table: bool,
    ) -> (f32, f32, f32, f32, f32) {
        let doc = &self.thread.timeline.docs[14];
        let piece = doc
            .blocks
            .iter()
            .find_map(|b| match b {
                Block::Table(rows) if table => Some(rows[0][0]),
                Block::Code(_, n) if !table => Some(*n),
                _ => None,
            })
            .unwrap();
        let sc = self.thread.timeline.sections.scroll(14, piece);
        let point = sc.bounds().center();
        (
            point.x.into(),
            point.y.into(),
            sc.offset().x.into(),
            sc.max_offset().width.into(),
            self.thread.scroll.offset().y.into(),
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn grid_takes_the_widest_measured_cell_even_when_a_row_is_short() {
        let rows = vec![vec![0, 1, 2], vec![3, 4], vec![5, 6, 7]];
        let widths = measure(&rows, |header, n| {
            assert_eq!(header, n < 3);
            [14., 9., 17., 4., 573.4, 19.1, 18., 2.][n]
        });
        assert_eq!(widths, [42., 597., 40.]);
    }
    #[test]
    fn horizontal_offsets_follow_the_document_through_prepend_and_streaming() {
        let turn = |id: &str| Message {
            id: id.into(),
            role: Role::Assistant(None),
            text: String::new(),
            images: vec![],
        };
        let mut sections = Sections::default();
        sections
            .scroll(1, 2)
            .set_offset(gpui::point(px(-45.), px(0.)));
        sections.insert(0, 3);
        assert_eq!(sections.scroll(1, 2).offset().x, px(0.));
        assert_eq!(sections.scroll(4, 2).offset().x, px(-45.));
        let mut rows = vec![turn("old"); 5];
        sections.update(4, &rows, &rows);
        assert_eq!(sections.scroll(4, 2).offset().x, px(-45.));
        let old = rows.clone();
        rows[4] = turn("new");
        sections.update(4, &old, &rows);
        assert_eq!(sections.scroll(4, 2).offset().x, px(0.));
    }
}
