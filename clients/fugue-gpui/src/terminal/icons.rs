//! Private-use icons use the same face order and center1 placement as
//! TerminalCustomGlyphs.swift. DirectWrite loads the bundled face in memory.
use super::*;
use gpui::{Font, FontId, GlyphId, WindowTextSystem};
use std::{borrow::Cow, cell::RefCell};

const FAMILY: &str = "Symbols Nerd Font";
const DATA: &[u8] =
    include_bytes!("../../../../shared/resources/SymbolFonts/SymbolsNerdFont-Regular.ttf.lzfse");

pub(super) fn private(ch: char) -> bool {
    matches!(ch as u32, 0xe000..=0xf8ff | 0xf0000..=0xffffd | 0x100000..=0x10fffd)
}

fn decode() -> anyhow::Result<Vec<u8>> {
    let mut bytes = Vec::new();
    lzfse_rust::decode_bytes(DATA, &mut bytes)?;
    Ok(bytes)
}

#[derive(Clone, Copy)]
struct Icon {
    face: FontId,
    glyph: GlyphId,
    // Bounds relative to the baseline, in ems. Resolve once at any scale.
    ink: Bounds<Pixels>,
}

fn resolve(system: &WindowTextSystem, font: &Font, ch: char) -> Option<Icon> {
    let face = system.resolve_font(font);
    let ink = system.typographic_bounds(face, px(1.), ch).ok()?;
    // DirectWrite reports a successful lookup with glyph index zero when
    // the face lacks a character. Its .notdef box must not win over an
    // explicit fallback. U+10FFFF is a noncharacter, never a private icon.
    if ink.size.width <= px(0.)
        || ink.size.height <= px(0.)
        || system.typographic_bounds(face, px(1.), '\u{10ffff}').ok() == Some(ink)
    {
        return None;
    }
    let mut buf = [0; 4];
    let text = ch.encode_utf8(&mut buf);
    let run = TextRun {
        len: text.len(),
        font: font.clone(),
        color: gpui::black(),
        background_color: None,
        underline: None,
        strikethrough: None,
    };
    let line = system.layout_line(text, px(16.), &[run], None);
    let [run] = line.runs.as_slice() else {
        return None;
    };
    let [glyph] = run.glyphs.as_slice() else {
        return None;
    };
    // Never apply one face's metrics to an automatic fallback glyph.
    (run.font_id == face).then_some(Icon {
        face,
        glyph: glyph.id,
        ink,
    })
}

#[derive(Default)]
struct Cache {
    bundled: Option<bool>,
    entries: HashMap<(Font, char), (u64, Option<Icon>)>,
    tick: u64,
}

#[derive(Default)]
struct Icons(RefCell<Cache>);
impl gpui::Global for Icons {}

impl Cache {
    fn lookup(&mut self, system: &WindowTextSystem, primary: &Font, ch: char) -> Option<Icon> {
        let key = (primary.clone(), ch);
        self.tick = self.tick.wrapping_add(1);
        if let Some((last, icon)) = self.entries.get_mut(&key) {
            *last = self.tick;
            return *icon;
        }
        let icon = self.find(system, primary, ch);
        if self.entries.len() == 256 {
            if let Some(oldest) = self
                .entries
                .iter()
                .min_by_key(|(_, (t, _))| *t)
                .map(|(k, _)| k.clone())
            {
                self.entries.remove(&oldest);
            }
        }
        self.entries.insert(key, (self.tick, icon));
        icon
    }

    fn find(&mut self, system: &WindowTextSystem, primary: &Font, ch: char) -> Option<Icon> {
        if let Some(icon) = resolve(system, primary, ch) {
            return Some(icon);
        }
        if let Some(fallbacks) = &primary.fallbacks {
            for family in fallbacks.fallback_list() {
                if crate::typography::family(family).is_some() {
                    if let Some(icon) = resolve(system, &gpui::font(family.clone()), ch) {
                        return Some(icon);
                    }
                }
            }
        }
        if *self.bundled.get_or_insert_with(|| {
            match decode().and_then(|data| system.add_fonts(vec![Cow::Owned(data)])) {
                Ok(()) => true,
                Err(error) => {
                    tracing::warn!(%error, "Could not load the bundled terminal symbols");
                    false
                }
            }
        }) {
            if let Some(icon) = resolve(system, &gpui::font(FAMILY), ch) {
                return Some(icon);
            }
        }
        crate::typography::family("Adwaita Mono NF")
            .and_then(|_| resolve(system, &gpui::font("Adwaita Mono NF"), ch))
    }
}

fn trailing_space(row: &RenderedRow, col: usize, cursor: Option<usize>) -> bool {
    let here = &row.cells[col];
    let next = col + 1;
    let Some(c) = row.cells.get(next) else {
        return false;
    };
    cursor != Some(next)
        && matches!(c.ch, ' ' | '\u{2002}' | '\0')
        && !c.wide_spacer
        && c.selected == here.selected
        && c.bg == here.bg
        && c.search_bg == here.search_bg
        && row.display_bg(next) == row.display_bg(col)
        && !row.clusters.iter().any(|(column, _)| *column == next)
}

fn placement(
    cell: Bounds<Pixels>,
    wide: bool,
    extra: bool,
    cap: Pixels,
    face_height: Pixels,
    em: Pixels,
    ink: Bounds<Pixels>,
) -> (gpui::Point<Pixels>, Pixels) {
    let width = cell.size.width / if wide { 2. } else { 1. };
    let limit = width * if wide || extra { 1.84 } else { 0.95 };
    let height = (cap * 2. + face_height.max(px(1.))) * (0.88 / 3.);
    let size = f32::from(em)
        .min(limit / ink.size.width)
        .min(height / ink.size.height);
    let x = cell.left() + ((cell.size.width - ink.size.width * size) / 2.).max(px(0.));
    let origin = point(
        x - ink.left() * size,
        cell.center().y + ink.center().y * size,
    );
    (origin, px(size))
}

pub(super) fn paint(
    row: &RenderedRow,
    col: usize,
    cursor: Option<usize>,
    cell: Bounds<Pixels>,
    font: &Font,
    em: Pixels,
    color: Hsla,
    window: &mut Window,
    cx: &mut App,
) -> bool {
    if !cx.has_global::<Icons>() {
        cx.set_global(Icons::default());
    }
    let system = window.text_system();
    let item = &row.cells[col];
    let Some(icon) = cx
        .global::<Icons>()
        .0
        .borrow_mut()
        .lookup(system, font, item.ch)
    else {
        return false;
    };
    let primary = system.resolve_font(font);
    let extra = !item.wide && trailing_space(row, col, cursor);
    let (origin, size) = placement(
        cell,
        item.wide,
        extra,
        system.cap_height(primary, em),
        system.ascent(primary, em) - system.descent(primary, em),
        em,
        icon.ink,
    );
    let mut clip = cell;
    if extra {
        clip.size.width *= 2.;
    }
    window.with_content_mask(Some(gpui::ContentMask { bounds: clip }), |w| {
        w.paint_glyph(origin, icon.face, icon.glyph, size, color)
            .is_ok()
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bundled_font_matches_the_server_copy() {
        use std::io::Read;
        let data = decode().unwrap();
        assert_eq!(&data[..4], b"\0\x01\0\0");
        assert!(data
            .windows(18)
            .any(|s| s == b"\0S\0y\0m\0b\0o\0l\0s\0N\0F"));
        #[cfg(windows)]
        {
            let gzip = include_bytes!(
                "../../../../server/crates/fugue-feishu/assets/symbols-nerd-font.ttf.gz"
            );
            let mut web = Vec::new();
            flate2::read::GzDecoder::new(&gzip[..])
                .read_to_end(&mut web)
                .unwrap();
            assert_eq!(data.len(), web.len());
            assert!(data == web);
        }
    }

    #[test]
    fn private_ranges_exclude_noncharacters_and_regular_unicode() {
        for cp in [0xe000, 0xf8ff, 0xf0000, 0xffffd, 0x100000, 0x10fffd] {
            assert!(private(char::from_u32(cp).unwrap()));
        }
        for cp in [0x41, 0x4e2d, 0xf900, 0xffffe, 0x10ffff] {
            assert!(!private(char::from_u32(cp).unwrap()));
        }
    }

    #[test]
    fn icon_room_stops_at_ink_paper_selection_cursor_and_combining_marks() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        pane.fixture_output(
            "\u{f07b} \u{f07b}x\u{f07b}\x1b[44m \x1b[0m\u{f07b} \u{301}".as_bytes(),
        );
        let theme = FugueTheme::default_light();
        let (rows, ..) = pane.snapshot_lines(theme, Default::default());
        assert!(trailing_space(&rows[0], 0, None));
        assert!(!trailing_space(&rows[0], 0, Some(1)));
        for col in [2, 4, 6, 99] {
            assert!(!trailing_space(&rows[0], col, None));
        }
        pane.select_cells((0, 0), (0, 0));
        let (rows, ..) = pane.snapshot_lines(theme, Default::default());
        assert!(!trailing_space(&rows[0], 0, None));
        pane.select_cells((0, 0), (1, 0));
        let (rows, ..) = pane.snapshot_lines(theme, Default::default());
        assert!(trailing_space(&rows[0], 0, None));
    }

    #[test]
    fn center1_uses_mac_width_limits_and_ink_bearings() {
        let ink = bounds(point(px(0.12), px(-0.2)), size(px(1.), px(0.4)));
        for (cells, extra, expected) in [(1., false, 7.6), (1., true, 14.72), (2., false, 14.72)] {
            let rect = bounds(point(px(30.), px(20.)), size(px(cells * 8.), px(18.)));
            let (origin, em) = placement(rect, cells > 1., extra, px(11.), px(16.), px(16.), ink);
            assert!((f32::from(em) - expected).abs() < 0.001);
            let left = f32::from(origin.x) + 0.12 * expected;
            assert!((left - (30. + ((cells * 8. - expected) / 2.).max(0.))).abs() < 0.001);
            assert_eq!(origin.y, px(29.));
        }
        let tall = bounds(point(px(0.), px(0.)), size(px(0.5), px(1.)));
        let rect = bounds(point(px(0.), px(0.)), size(px(8.), px(18.)));
        let (_, em) = placement(rect, false, true, px(10.), px(16.), px(16.), tall);
        assert!((f32::from(em) - 10.56).abs() < 0.001);
    }
}
