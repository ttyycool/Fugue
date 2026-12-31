//! Kitty graphics carried in the PTY byte stream. Never resolve file,
//! temporary file or shared memory names supplied by a terminal application.
use super::*;
use alacritty_terminal::vte::{ansi::Handler, Params};
use base64::{engine::general_purpose::STANDARD, Engine};
use gpui::RenderImage;
use std::collections::HashMap;
use std::time::Instant;

mod animation;
mod restore;

const MAX_BODY: usize = 8 * 1024 * 1024;
const MAX_BITMAP: usize = 16 * 1024 * 1024;
const MAX_STORE: usize = 64 * 1024 * 1024;
const MAX_ENTRIES: usize = 256;
const INTRO: &[u8] = b"\x1b_G";

#[derive(Default)]
pub(super) struct Scanner {
    prefix: usize,
    body: Option<Vec<u8>>,
    escaped: bool,
    overflow: bool,
}

impl Processor {
    // Keep at most two undecided bytes across reads. Ordinary PTY output
    // goes to both existing parsers unchanged and without allocating.
    pub(super) fn advance(&mut self, term: &mut Term<TermEventProxy>, mut bytes: &[u8]) {
        let mut anchor = term
            .grid()
            .history_size()
            .saturating_sub(term.grid().display_offset());
        while !bytes.is_empty() {
            if let Some(body) = &mut self.scanner.body {
                if self.scanner.escaped {
                    self.scanner.escaped = false;
                    let command = self.scanner.body.take().unwrap();
                    if bytes[0] != b'\\' {
                        // A new escape sequence cancelled the APC.
                        self.scanner.prefix = 1;
                        self.images.pending = None;
                        continue;
                    }
                    bytes = &bytes[1..];
                    if self.scanner.overflow {
                        self.images.pending = None;
                    } else {
                        self.finish_sync(term);
                        // The viewport applies evictions once per read. A placement
                        // created after an eviction already uses the new history.
                        let grid = term.grid();
                        let lost = if grid.display_offset() == 0 {
                            anchor = grid.history_size();
                            0
                        } else {
                            anchor.saturating_sub(
                                grid.history_size().saturating_sub(grid.display_offset()),
                            )
                        };
                        self.images
                            .command(term, &command, lost, self.reply.as_ref());
                    }
                    continue;
                }
                let n = bytes
                    .iter()
                    .position(|b| matches!(b, 0x18 | 0x1a | 0x1b))
                    .unwrap_or(bytes.len());
                self.scanner.overflow |= n > MAX_BODY - body.len();
                if !self.scanner.overflow {
                    body.extend_from_slice(&bytes[..n]);
                }
                bytes = &bytes[n..];
                if let Some((&end, rest)) = bytes.split_first() {
                    bytes = rest;
                    if end == 0x1b {
                        self.scanner.escaped = true;
                    } else {
                        self.scanner.body = None;
                        self.images.pending = None;
                    }
                }
            } else if self.scanner.prefix > 0 {
                let n = self.scanner.prefix;
                if bytes[0] != INTRO[n] {
                    self.scanner.prefix = 0;
                    self.advance_text(term, &INTRO[..n]);
                    continue;
                }
                bytes = &bytes[1..];
                self.scanner.prefix += 1;
                if self.scanner.prefix == INTRO.len() {
                    self.scanner = Scanner {
                        body: Some(Vec::new()),
                        ..Scanner::default()
                    };
                }
            } else {
                if !bytes.contains(&0x1b) {
                    self.advance_text(term, bytes);
                    return;
                }
                let mut end = 0;
                while let Some(i) = bytes[end..].iter().position(|b| *b == 0x1b) {
                    end += i;
                    if bytes[end..].starts_with(INTRO) || INTRO.starts_with(&bytes[end..]) {
                        break;
                    }
                    end += 1;
                }
                if bytes.get(end) != Some(&0x1b) {
                    end = bytes.len();
                }
                if end > 0 {
                    self.advance_text(term, &bytes[..end]);
                }
                bytes = &bytes[end..];
                if !bytes.is_empty() {
                    self.scanner.prefix = 1;
                    bytes = &bytes[1..];
                }
            }
        }
    }
}

#[derive(Default)]
struct Command {
    action: u8,
    id: u32,
    placement: u32,
    format: u32,
    width: u32,
    height: u32,
    cols: u32,
    rows: u32,
    z: i32,
    x: u32,
    y: u32,
    w: u32,
    h: u32,
    upper_x: u32,
    upper_y: u32,
    quiet: u32,
    stay: bool,
    delete: u8,
    compressed: bool,
    more: bool,
    data: Vec<u8>,
    // A snapshot taken between two Kitty chunks carries the already
    // decoded prefix. Padding in the final base64 quartet is independent.
    prefix: Vec<u8>,
}

impl Command {
    fn parse(header: &[u8]) -> Option<Self> {
        if header.len() > 1024 {
            return None;
        }
        let mut cmd = Self {
            action: b't',
            format: 32,
            delete: b'a',
            ..Self::default()
        };
        for field in std::str::from_utf8(header)
            .ok()?
            .split(',')
            .filter(|s| !s.is_empty())
        {
            let (key, value) = field.split_once('=')?;
            let number = || value.parse::<u32>().ok();
            match key {
                "a" if value.len() == 1 => cmd.action = value.as_bytes()[0],
                "d" if value.len() == 1 => cmd.delete = value.as_bytes()[0],
                "t" if value == "d" => (),
                "i" => cmd.id = number()?,
                "p" => cmd.placement = number()?,
                "f" => cmd.format = number()?,
                "s" => cmd.width = number()?,
                "v" => cmd.height = number()?,
                "c" => cmd.cols = number()?,
                "r" => cmd.rows = number()?,
                "z" => cmd.z = value.parse().ok()?,
                "C" => cmd.stay = value == "1",
                "m" => cmd.more = value == "1",
                "o" if value == "z" => cmd.compressed = true,
                "x" => cmd.x = number()?,
                "y" => cmd.y = number()?,
                "w" => cmd.w = number()?,
                "h" => cmd.h = number()?,
                "X" => cmd.upper_x = number()?,
                "Y" => cmd.upper_y = number()?,
                "q" => cmd.quiet = number()?,
                _ => return None,
            }
        }
        Some(cmd)
    }

    fn bitmap(&self) -> Option<image::RgbaImage> {
        let mut data = self.prefix.clone();
        STANDARD.decode_vec(&self.data, &mut data).ok()?;
        if data.len() > MAX_BODY {
            return None;
        }
        if self.compressed {
            #[cfg(windows)]
            {
                use std::io::Read;
                let mut raw = Vec::new();
                flate2::read::ZlibDecoder::new(&data[..])
                    .take(MAX_BITMAP as u64 + 1)
                    .read_to_end(&mut raw)
                    .ok()?;
                if raw.len() > MAX_BITMAP {
                    return None;
                }
                data = raw;
            }
            #[cfg(not(windows))]
            return None;
        }
        let mut pixels = match self.format {
            24 | 32 => {
                let (w, h) = (self.width, self.height);
                let len = bitmap_size(w, h)?;
                let channels = (self.format / 8) as usize;
                if data.len() != len / 4 * channels {
                    return None;
                }
                let mut pixels = image::RgbaImage::new(w, h);
                for (out, rgb) in pixels.pixels_mut().zip(data.chunks_exact(channels)) {
                    *out =
                        image::Rgba([rgb[0], rgb[1], rgb[2], rgb.get(3).copied().unwrap_or(255)]);
                }
                pixels
            }
            100 => {
                let reader = || {
                    image::ImageReader::with_format(
                        std::io::Cursor::new(&data),
                        image::ImageFormat::Png,
                    )
                };
                let (w, h) = reader().into_dimensions().ok()?;
                bitmap_size(w, h)?;
                let mut limits = image::Limits::default();
                limits.max_alloc = Some(MAX_BITMAP as u64 * 2);
                let mut decoder = reader();
                decoder.limits(limits);
                decoder.decode().ok()?.into_rgba8()
            }
            _ => return None,
        };
        // RenderImage takes BGRA, with straight alpha.
        for pixel in pixels.pixels_mut() {
            pixel.0.swap(0, 2);
        }
        Some(pixels)
    }
}

fn bitmap_size(w: u32, h: u32) -> Option<usize> {
    if !(1..=4096).contains(&w) || !(1..=4096).contains(&h) {
        return None;
    }
    let n = w as usize * h as usize * 4;
    (n <= MAX_BITMAP).then_some(n)
}

pub(super) enum Erase {
    Reset,
    Screen,
    History,
    Alternate,
}

impl Erase {
    pub(super) fn parse(params: &Params, prefix: &[u8], action: char) -> Option<Self> {
        match (prefix, action) {
            (b"", 'J') => match params.iter().next()? {
                [2] => Some(Self::Screen),
                [3] => Some(Self::History),
                _ => None,
            },
            (b"?", 'h' | 'l') if params.iter().any(|p| p == [1049]) => Some(Self::Alternate),
            _ => None,
        }
    }
}

struct Bitmap {
    frames: animation::Frames,
    width: u32,
    height: u32,
    bytes: usize,
    anonymous: bool,
}

#[derive(Clone)]
pub(super) struct Placement {
    pub(super) alternate: bool,
    id: u32,
    placement: u32,
    pub(super) row: i32,
    pub(super) col: usize,
    cols: u32,
    rows: u32,
    layout: Layout,
    z: i32,
}

// Keep the original pixel rectangle as well as its display size. Only
// cursor movement and row visibility round up to whole cells.
#[derive(Clone)]
struct Layout {
    source: [u32; 4],
    original: (u32, u32),
    requested: (u32, u32),
    offset: (u32, u32),
    inset: (f32, f32),
    extent: (f32, f32),
}

impl Layout {
    fn new(cmd: &Command, image: &Bitmap) -> Option<Self> {
        let (x, y) = (cmd.x, cmd.y);
        let w = image
            .width
            .checked_sub(x)?
            .min(if cmd.w == 0 { image.width } else { cmd.w });
        let h = image
            .height
            .checked_sub(y)?
            .min(if cmd.h == 0 { image.height } else { cmd.h });
        if w == 0 || h == 0 {
            return None;
        }
        Some(Self {
            source: [x, y, w, h],
            original: (image.width, image.height),
            requested: (cmd.cols, cmd.rows),
            offset: (cmd.upper_x, cmd.upper_y),
            inset: (0., 0.),
            extent: (0., 0.),
        })
    }

    fn measure(&mut self, (cw, ch): (u32, u32)) -> (u32, u32) {
        let [_, _, w, h] = self.source;
        let dx = self.offset.0.min(cw - 1);
        let dy = self.offset.1.min(ch - 1);
        let scale = |n: u32, a: u32, b: u32| {
            ((u64::from(n) * u64::from(a) + u64::from(b) / 2) / u64::from(b)).min(u32::MAX as u64)
                as u32
        };
        let (width, height) = match self.requested {
            (0, 0) => (w, h),
            (0, r) => {
                let height = r.saturating_mul(ch) - dy;
                (scale(height, w, h), height)
            }
            (c, 0) => {
                let width = c.saturating_mul(cw) - dx;
                (width, scale(width, h, w))
            }
            (c, r) => (c.saturating_mul(cw) - dx, r.saturating_mul(ch) - dy),
        };
        self.inset = (dx as f32 / cw as f32, dy as f32 / ch as f32);
        self.extent = (width as f32 / cw as f32, height as f32 / ch as f32);
        (
            width.saturating_add(dx).div_ceil(cw),
            height.saturating_add(dy).div_ceil(ch),
        )
    }
}

#[derive(Default)]
pub(super) struct Images {
    pub(super) cell: Option<(u32, u32)>,
    pending: Option<Command>,
    serial: u32,
    bitmaps: HashMap<(bool, u32), Bitmap>,
    pub(super) placements: Vec<Placement>,
}

impl Images {
    pub(super) fn metrics(&mut self, size: PtySizePayload) {
        if size.cell_width > 0 && size.cell_height > 0 {
            let cell = (size.cell_width, size.cell_height);
            if self.cell != Some(cell) {
                self.cell = Some(cell);
                for p in &mut self.placements {
                    (p.cols, p.rows) = p.layout.measure(cell);
                }
            }
        }
    }

    pub(super) fn active(&self) -> bool {
        !self.bitmaps.is_empty() || self.pending.is_some()
    }

    pub(super) fn primary(&self) -> bool {
        self.placements.iter().any(|p| !p.alternate)
    }

    pub(super) fn collect(&mut self) {
        self.bitmaps.retain(|&(alt, id), image| {
            !image.anonymous
                || self
                    .placements
                    .iter()
                    .any(|p| (p.alternate, p.id) == (alt, id))
        });
    }

    pub(super) fn trim(&mut self, dropped: usize) {
        self.placements.retain_mut(|p| {
            if p.alternate {
                return true;
            }
            p.row -= dropped as i32;
            p.row + p.rows as i32 > 0
        });
        self.collect();
    }

    pub(super) fn erase(&mut self, erase: Erase, term: &Term<TermEventProxy>, old_history: usize) {
        if !self.active() {
            return;
        }
        let alternate = term.mode().contains(TermMode::ALT_SCREEN);
        match erase {
            Erase::Reset => {
                *self = Self {
                    cell: self.cell,
                    ..Default::default()
                }
            }
            Erase::Alternate => {
                self.pending = None;
                self.placements.retain(|p| !p.alternate);
                self.bitmaps.retain(|&(alt, _), _| !alt);
            }
            Erase::Screen => {
                // Alacritty may push the old screen into scrollback.
                let first = term.grid().history_size() as i32;
                self.placements
                    .retain(|p| p.alternate != alternate || p.row + p.rows as i32 <= first);
            }
            Erase::History if !alternate => self.trim(old_history),
            Erase::History => (),
        }
        self.collect();
    }

    fn command(
        &mut self,
        term: &mut Term<TermEventProxy>,
        body: &[u8],
        lost: usize,
        reply: Option<&TermEventProxy>,
    ) {
        let mut parts = body.splitn(2, |b| *b == b';');
        let header = parts.next().unwrap_or_default();
        let Some(next) = Command::parse(header) else {
            self.pending = None;
            return;
        };
        let mut cmd = match self.pending.take() {
            Some(mut pending)
                if header
                    .split(|b| *b == b',')
                    .all(|f| f.starts_with(b"m=") || f.starts_with(b"q=") || f.is_empty()) =>
            {
                pending.more = next.more;
                pending
            }
            _ => next,
        };
        let alternate = term.mode().contains(TermMode::ALT_SCREEN);
        let key = (alternate, cmd.id);
        if matches!(cmd.action, b'a' | b'c') {
            if let Some(image) = self.bitmaps.get_mut(&key) {
                if cmd.action == b'a' {
                    image.frames.control(&cmd);
                } else {
                    image.compose(&cmd);
                }
            }
            return;
        }
        if cmd.action == b'd' {
            if matches!(cmd.delete, b'f' | b'F') {
                if self
                    .bitmaps
                    .get_mut(&key)
                    .is_some_and(|bitmap| bitmap.delete_frame(cmd.rows, cmd.delete == b'F'))
                {
                    self.bitmaps.remove(&key);
                    self.placements.retain(|p| (p.alternate, p.id) != key);
                }
                return;
            }
            let all = matches!(cmd.delete, b'a' | b'A');
            if !all && !matches!(cmd.delete, b'i' | b'I') {
                return;
            }
            self.placements.retain(|p| {
                p.alternate != alternate
                    || (!all
                        && (p.id != cmd.id || (cmd.placement != 0 && p.placement != cmd.placement)))
            });
            if cmd.delete.is_ascii_uppercase() {
                self.bitmaps.retain(|&(alt, id), _| {
                    alt != alternate
                        || (!all && id != cmd.id)
                        || self
                            .placements
                            .iter()
                            .any(|p| (p.alternate, p.id) == (alt, id))
                });
            }
            self.collect();
            return;
        }
        if matches!(cmd.action, b't' | b'T' | b'f' | b'q') {
            let data = parts.next().unwrap_or_default();
            if data.len() > MAX_BODY - cmd.data.len() {
                return;
            }
            cmd.data.extend_from_slice(data);
            if cmd.more {
                self.pending = Some(cmd);
                return;
            }
            if cmd.action == b'q' {
                // Only a local PTY has a reply sink. A server or replayed
                // snapshot must never inject a second response into the TUI.
                if let Some(proxy) = reply.filter(|_| cmd.id != 0 && cmd.quiet < 2) {
                    let valid = cmd.bitmap().is_some();
                    if !valid || cmd.quiet == 0 {
                        let result = if valid { "OK" } else { "EINVAL:invalid image" };
                        proxy.send_event(TermEvent::PtyWrite(format!(
                            "\x1b_Gi={};{result}\x1b\\",
                            cmd.id
                        )));
                    }
                }
                return;
            }
            if cmd.action == b'f' {
                let used = self.bitmaps.values().map(|b| b.bytes).sum::<usize>();
                if let Some(bitmap) = self.bitmaps.get_mut(&key) {
                    bitmap.transmit_frame(&cmd, MAX_STORE.saturating_sub(used));
                }
                return;
            }
            let anonymous = cmd.id == 0;
            if anonymous {
                if cmd.action != b'T' {
                    return;
                }
                loop {
                    self.serial = self.serial.wrapping_sub(1);
                    if !self.bitmaps.contains_key(&(alternate, self.serial)) {
                        break;
                    }
                }
                cmd.id = self.serial;
            }
            let key = (alternate, cmd.id);
            if self.bitmaps.len() >= MAX_ENTRIES && !self.bitmaps.contains_key(&key) {
                return;
            }
            let Some(pixels) = cmd.bitmap() else {
                return;
            };
            let bytes = pixels.as_raw().len();
            let used = self
                .bitmaps
                .iter()
                .filter(|(k, _)| **k != key)
                .map(|(_, b)| b.bytes)
                .sum::<usize>();
            if bytes + used > MAX_STORE {
                return;
            }
            let bitmap = Bitmap {
                width: pixels.width(),
                height: pixels.height(),
                bytes,
                anonymous,
                frames: animation::Frames::new(pixels),
            };
            if self.bitmaps.insert(key, bitmap).is_some() {
                self.placements.retain(|p| (p.alternate, p.id) != key);
            }
            if cmd.action == b't' {
                return;
            }
        } else if cmd.action != b'p' {
            return;
        }
        let Some(bitmap) = self.bitmaps.get(&(alternate, cmd.id)) else {
            return;
        };
        if cmd.cols > 4096 || cmd.rows > 4096 {
            self.collect();
            return;
        }
        let Some(mut layout) = Layout::new(&cmd, bitmap) else {
            self.collect();
            return;
        };
        let (cols, rows) = layout.measure(self.cell.unwrap_or((9, 20)));
        if cols == 0 || rows == 0 || cols > 4096 || rows > 4096 {
            self.collect();
            return;
        }
        if cmd.placement != 0 {
            self.placements
                .retain(|p| (p.alternate, p.id, p.placement) != (alternate, cmd.id, cmd.placement));
        }
        if self.placements.len() >= MAX_ENTRIES {
            self.collect();
            return;
        }
        let point = term.grid().cursor.point;
        let col = point.column.0;
        let row = (term.grid().history_size() + lost) as i32 + point.line.0;
        let index = self.placements.partition_point(|p| p.z <= cmd.z);
        self.placements.insert(
            index,
            Placement {
                alternate,
                id: cmd.id,
                placement: cmd.placement,
                col,
                row,
                cols,
                rows,
                layout,
                z: cmd.z,
            },
        );
        if !cmd.stay {
            let target = col + cols as usize;
            let wraps = target >= term.columns();
            let lines = rows as usize - 1 + usize::from(wraps);
            let remaining = term
                .screen_lines()
                .saturating_sub(point.line.0 as usize + 1);
            for _ in 0..lines.min(remaining + term.screen_lines()) {
                term.linefeed();
            }
            term.goto_col(if wraps { 0 } else { target });
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(super) enum Layer {
    BelowBackground,
    BelowText,
    AboveText,
}

impl Placement {
    fn layer(&self) -> Layer {
        match self.z {
            ..=-1_073_741_825 => Layer::BelowBackground,
            ..=-1 => Layer::BelowText,
            _ => Layer::AboveText,
        }
    }
}

pub(super) struct Draw {
    place: Placement,
    next: Option<Instant>,
    texture: Arc<RenderImage>,
}

impl Images {
    // Called with the same grid lock and offset as the text snapshot. Each
    // mirror can scroll independently without modifying shared placements.
    pub(super) fn snapshot(
        &mut self,
        term: &Term<TermEventProxy>,
        offset: i32,
        rows: usize,
        now: Instant,
        out: &mut Vec<Draw>,
    ) {
        let alt = term.mode().contains(TermMode::ALT_SCREEN);
        let first = term.grid().history_size() as i32 - offset;
        for p in &self.placements {
            let row = p.row - first;
            if p.alternate != alt || row >= rows as i32 || row + p.rows as i32 <= 0 {
                continue;
            }
            if let Some(image) = self.bitmaps.get_mut(&(alt, p.id)) {
                let (texture, next) = image.frames.display(now);
                out.push(Draw {
                    place: Placement { row, ..p.clone() },
                    texture,
                    next,
                });
            }
        }
    }
}

// GPUI filters the entire atlas linearly. Duplicate the edge texels so
// magnified images never interpolate with empty space or an adjacent tile.
// Keep Kitty frame composition, snapshots and source coordinates unpadded.
fn atlas_image(image: &RenderImage, (width, height): (u32, u32)) -> Arc<RenderImage> {
    let data = image.as_bytes(0).expect("decoded terminal frame");
    let stride = width as usize * 4;
    let mut pixels = Vec::with_capacity((stride + 8) * (height as usize + 2));
    for y in 0..height as usize + 2 {
        let offset = y.saturating_sub(1).min(height as usize - 1) * stride;
        let row = &data[offset..offset + stride];
        pixels.extend_from_slice(&row[..4]);
        pixels.extend_from_slice(row);
        pixels.extend_from_slice(&row[stride - 4..]);
    }
    let padded =
        image::RgbaImage::from_raw(width + 2, height + 2, pixels).expect("padded terminal frame");
    Arc::new(RenderImage::new([image::Frame::new(padded)]))
}

pub(super) struct Grid<'a> {
    draws: &'a [Draw],
    textures: HashMap<usize, Arc<RenderImage>>,
    clip: Bounds<Pixels>,
    cell: Pixels,
    line: Pixels,
    first: f32,
}

impl<'a> Grid<'a> {
    pub(super) fn new(
        pane: Uuid,
        draws: &'a [Draw],
        clip: Bounds<Pixels>,
        cell: Pixels,
        line: Pixels,
        first: f32,
        window: &mut Window,
        cx: &mut App,
    ) -> Self {
        // Keep one atlas reference per visible texture, including repeated
        // placements. Release it when the last frame with that image expires.
        let mut grid = Self {
            draws,
            textures: HashMap::new(),
            clip,
            cell,
            line,
            first,
        };
        let mask = clip.intersect(&window.content_mask().bounds);
        let mut next = None;
        for draw in draws {
            if !grid.area(&draw.place).intersects(&mask) {
                continue;
            }
            next = next.into_iter().chain(draw.next).min();
            let id = draw.texture.id.0;
            grid.textures.entry(id).or_insert_with(|| {
                window
                    .use_keyed_state(("terminal-image", id), cx, |_, cx| {
                        cx.on_release(|image: &mut Arc<RenderImage>, cx| {
                            let image = image.clone();
                            cx.defer(move |cx| cx.drop_image(image, None));
                        })
                        .detach();
                        atlas_image(&draw.texture, draw.place.layout.original)
                    })
                    .read(cx)
                    .clone()
            });
        }
        if let Some(deadline) = next {
            animation::schedule(pane, deadline, window, cx);
        }
        grid
    }

    fn area(&self, p: &Placement) -> Bounds<Pixels> {
        let layout = &p.layout;
        bounds(
            point(
                self.clip.left() + self.cell * (p.col as f32 + layout.inset.0),
                self.clip.top() + self.line * (p.row as f32 - self.first + layout.inset.1),
            ),
            size(self.cell * layout.extent.0, self.line * layout.extent.1),
        )
    }

    pub(super) fn paint(&self, layer: Layer, window: &mut Window) {
        if self.draws.is_empty() {
            return;
        }
        window.with_content_mask(Some(gpui::ContentMask { bounds: self.clip }), |window| {
            for draw in self.draws {
                let p = &draw.place;
                if p.layer() != layer {
                    continue;
                }
                let area = self.area(p);
                if !area.intersects(&window.content_mask().bounds) {
                    continue;
                }
                // GPUI samples an entire image. Map the requested source rect
                // onto the placement and mask away all pixels outside it.
                let Some(texture) = self.textures.get(&draw.texture.id.0) else {
                    continue;
                };
                let [x, y, w, h] = p.layout.source;
                let (iw, ih) = p.layout.original;
                let sx = area.size.width / w as f32;
                let sy = area.size.height / h as f32;
                let sprite = bounds(
                    point(
                        area.left() - sx * (x + 1) as f32,
                        area.top() - sy * (y + 1) as f32,
                    ),
                    size(sx * (iw + 2) as f32, sy * (ih + 2) as f32),
                );
                window.with_content_mask(Some(gpui::ContentMask { bounds: area }), |window| {
                    let _ =
                        window.paint_image(sprite, Default::default(), texture.clone(), 0, false);
                });
            }
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const QUAD: &[u8] = b"\x1b_Ga=T,f=24,s=2,v=2,c=8,r=4,i=1,q=2;/wAAAP8AAAD///8A\x1b\\";
    const STRIP: &[u8] = b"\x1b_Ga=T,f=24,s=1,v=1,c=16,r=1,i=2,z=-1,C=1,q=2;AICA\x1b\\";

    #[test]
    fn atlas_padding_extends_each_corner_without_changing_source_pixels() {
        let source = image::RgbaImage::from_fn(2, 2, |x, y| image::Rgba([x as u8, y as u8, 9, 77]));
        let original = RenderImage::new([image::Frame::new(source)]);
        let atlas = atlas_image(&original, (2, 2));
        let expected = image::RgbaImage::from_fn(4, 4, |x, y| {
            image::Rgba([(x / 2) as u8, (y / 2) as u8, 9, 77])
        });
        assert_eq!(atlas.as_bytes(0).unwrap(), expected.as_raw());
        assert_eq!(original.as_bytes(0).unwrap().len(), 16);
    }

    fn visible(pane: &TerminalPane) -> Vec<Draw> {
        visible_at(pane, Instant::now())
    }

    fn visible_at(pane: &TerminalPane, now: Instant) -> Vec<Draw> {
        let mut out = Vec::new();
        let mut inner = pane.inner.lock().unwrap();
        let offset = pane.view_offset(&inner) as i32;
        let TermInner {
            term,
            processor,
            rows,
            ..
        } = &mut *inner;
        processor
            .images
            .snapshot(term, offset, *rows as usize, now, &mut out);
        out
    }

    #[test]
    fn mac_scene_split_at_every_byte_preserves_colors_text_and_cursor() {
        let (pane, mut wire) = TerminalPane::fixture_focus();
        for &byte in [QUAD, b"\r\n", STRIP, b"text over image"].concat().iter() {
            pane.fixture_output(&[byte]);
        }
        let draws = visible(&pane);
        assert_eq!(draws.len(), 2);
        let strip = &draws[0].place;
        let quad = &draws[1].place;
        assert_eq!(
            (strip.col, strip.row, strip.cols, strip.rows, strip.layer()),
            (0, 4, 16, 1, Layer::BelowText)
        );
        assert_eq!(
            (quad.col, quad.row, quad.cols, quad.rows, quad.layer()),
            (0, 0, 8, 4, Layer::AboveText)
        );
        assert_eq!(
            draws[1].texture.as_bytes(0).unwrap(),
            &[0, 0, 255, 255, 0, 255, 0, 255, 255, 0, 0, 255, 0, 255, 255, 255]
        );
        {
            let inner = pane.inner.lock().unwrap();
            let grid = inner.term.grid();
            assert_eq!(grid.cursor.point, TermPoint::new(Line(4), Column(15)));
            assert_eq!(grid[Line(4)][Column(0)].c, 't');
        }
        pane.fixture_output(b"\x1b_Ga=d,d=I,i=1,q=2\x1b\\");
        assert_eq!(
            visible(&pane)
                .iter()
                .map(|d| d.place.id)
                .collect::<Vec<_>>(),
            [2]
        );
        pane.fixture_output(b"\x1b_Ga=d,d=I,i=2,q=2\x1b\\");
        assert!(!pane.inner.lock().unwrap().processor.images.active());
        pane.expect_input(&mut wire, &[]);
    }

    #[test]
    fn chunks_reuse_a_single_bitmap_and_preserve_z_order() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        pane.fixture_output(b"\x1b_Ga=t,i=3,f=32,s=1,v=1,m=1;AQID\x1b\\");
        assert!(visible(&pane).is_empty());
        pane.fixture_output(b"\x1b_Gm=0;BA==\x1b\\\x1b_Ga=p,i=3,p=1,z=1,C=1\x1b\\\x1b_Ga=p,i=3,p=2,z=-1073741825,C=1\x1b\\\x1b_Ga=p,i=3,p=3,z=1,C=1\x1b\\");
        let draws = visible(&pane);
        assert_eq!(
            draws.iter().map(|d| d.place.placement).collect::<Vec<_>>(),
            [2, 1, 3]
        );
        assert_eq!(draws[0].place.layer(), Layer::BelowBackground);
        assert!(Arc::ptr_eq(&draws[0].texture, &draws[2].texture));
        assert_eq!(draws[1].texture.as_bytes(0).unwrap(), &[3, 2, 1, 4]);
        pane.fixture_output(b"\x1b_Ga=d,d=i,i=3,p=1\x1b\\");
        assert_eq!(visible(&pane).len(), 2);
        pane.fixture_output(b"\x1b_Ga=d,d=a\x1b\\\x1b_Ga=p,i=3\x1b\\");
        assert_eq!(visible(&pane).len(), 1);
    }

    #[test]
    fn primary_and_alternate_screens_clear_independently() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        pane.fixture_output(STRIP);
        pane.fixture_output(b"\x1b[?1049h");
        assert!(visible(&pane).is_empty());
        pane.fixture_output(QUAD);
        assert_eq!(visible(&pane)[0].place.id, 1);
        pane.fixture_output(b"\x1b[2J");
        assert!(visible(&pane).is_empty());
        pane.fixture_output(b"\x1b[?1049l");
        assert_eq!(visible(&pane)[0].place.id, 2);
        pane.fixture_output(b"\x1bc");
        assert!(visible(&pane).is_empty());
        assert!(!pane.inner.lock().unwrap().processor.images.active());
    }

    #[test]
    fn pictures_follow_scroll_history_per_mirror_and_reflow_with_text() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        let mirror = pane.mirror();
        pane.fixture_output(&[b'x'; 27]);
        pane.fixture_output(STRIP);
        pane.fixture_output(b"anchor");
        pane.inner.lock().unwrap().resize_grid(20, 24);
        let p = &visible(&pane)[0].place;
        // Shrinking wraps the original line into two document rows and
        // pushes the first one into history. Draw uses viewport coordinates.
        {
            let inner = pane.inner.lock().unwrap();
            let grid = inner.term.grid();
            assert_eq!(grid.history_size(), 1);
            assert_eq!((p.col, p.row), (7, 0));
            assert_eq!(inner.processor.images.placements[0].row, 1);
            let text = (p.col..p.col + 6)
                .map(|col| grid[Line(p.row)][Column(col)].c)
                .collect::<String>();
            assert_eq!(text, "anchor");
        }
        pane.fixture_output(&b"\r\n".repeat(30));
        assert!(visible(&pane).is_empty());
        mirror.scroll_to(8);
        assert_eq!(visible(&mirror)[0].place.row, 1);
        assert!(visible(&pane).is_empty());
        pane.fixture_output(b"\x1b[3J");
        assert!(visible(&mirror).is_empty());
    }

    #[test]
    fn invalid_and_non_direct_transfers_leave_text_and_escape_sequences_intact() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        pane.fixture_output(b"a\x1b_Ga=T,t=f,f=24,s=1,v=1;AICA\x1b\\b\x1b_Ga=T,s=4294967295,v=4294967295;AA==\x1b\\c");
        pane.fixture_output(b"\x1b_Ga=T,f=100;AAAA\x1b\\d\x1b_Ga=T;broken\x1b[2;1He");
        pane.fixture_output(b"\x1b_Ga=T,f=24,s=1,v=1;AICA\x18f");
        assert!(visible(&pane).is_empty());
        let inner = pane.inner.lock().unwrap();
        let grid = inner.term.grid();
        assert_eq!(
            (0..4)
                .map(|i| grid[Line(0)][Column(i)].c)
                .collect::<String>(),
            "abcd"
        );
        assert_eq!(grid[Line(1)][Column(0)].c, 'e');
        assert_eq!(grid[Line(1)][Column(1)].c, 'f');
        assert!(bitmap_size(4096, 4096).is_none());
    }

    const RED: &[u8] = b"\x1b_Ga=T,f=24,s=1,v=1,i=11,c=3,r=2,C=1,q=2;/wAA\x1b\\";
    const BLUE: &[u8] = b"\x1b_Ga=f,f=24,s=1,v=1,i=11,z=30,q=2;AAD/\x1b\\";
    const START: &[u8] = b"\x1b_Ga=a,i=11,r=1,z=30,s=3,v=1,q=2\x1b\\";

    #[test]
    fn playing_frames_share_a_clock_with_mirrors_and_pause_without_ticks() {
        use std::time::Duration;
        let (pane, mut wire) = TerminalPane::fixture_focus();
        let mirror = pane.mirror();
        let now = Instant::now();
        let gap = Duration::from_millis(30);
        pane.fixture_output(RED);
        assert!(visible_at(&pane, now)[0].next.is_none());
        pane.fixture_output(BLUE);
        assert!(visible_at(&pane, now)[0].next.is_none());
        pane.fixture_output(START);
        let first = &visible_at(&pane, now)[0];
        assert_eq!(first.next, Some(now + gap));
        assert_eq!(first.texture.as_bytes(0).unwrap(), &[0, 0, 255, 255]);
        let second = &visible_at(&mirror, now + gap)[0];
        assert_eq!(second.texture.as_bytes(0).unwrap(), &[255, 0, 0, 255]);
        assert!(Arc::ptr_eq(
            &second.texture,
            &visible_at(&pane, now + gap)[0].texture
        ));
        // A late tick only steps forward by one displayed frame.
        let late = now + gap * 5;
        assert!(Arc::ptr_eq(
            &first.texture,
            &visible_at(&pane, late)[0].texture
        ));
        pane.fixture_output(b"\x1b_Ga=a,i=11,s=1,c=2\x1b\\");
        let stopped = &visible_at(&pane, late + gap)[0];
        assert!(stopped.next.is_none());
        assert!(Arc::ptr_eq(&second.texture, &stopped.texture));
        pane.expect_input(&mut wire, &[]);
    }

    #[test]
    fn finite_and_streaming_animations_park_at_the_last_frame() {
        use std::time::Duration;
        for mode in [2, 3] {
            let (pane, _wire) = TerminalPane::fixture_focus();
            pane.fixture_output(RED);
            pane.fixture_output(BLUE);
            pane.fixture_output(format!("\x1b_Ga=a,i=11,r=1,z=30,s={mode},v=2\x1b\\").as_bytes());
            let now = Instant::now();
            let gap = Duration::from_millis(30);
            assert_eq!(visible_at(&pane, now)[0].next, Some(now + gap));
            assert_eq!(visible_at(&pane, now + gap)[0].next, Some(now + gap * 2));
            let last = &visible_at(&pane, now + gap * 2)[0];
            assert!(last.next.is_none());
            assert_eq!(last.texture.as_bytes(0).unwrap(), &[255, 0, 0, 255]);
            pane.fixture_output(b"\x1b_Ga=f,i=11,s=1,v=1,f=24,z=30;AP8A\x1b\\");
            let appended = &visible_at(&pane, now + gap * 3)[0];
            assert_eq!(appended.next.is_some(), mode == 2);
        }
    }

    #[test]
    fn hidden_animation_has_no_deadline_and_resumes_when_scrolled_back() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        pane.fixture_output(&[RED, BLUE, START].concat());
        assert!(visible(&pane)[0].next.is_some());
        pane.fixture_output(&b"\r\n".repeat(30));
        assert!(visible(&pane).is_empty());
        let mirror = pane.mirror();
        mirror.scroll_to(7);
        assert!(visible(&mirror)[0].next.is_some());
        assert!(visible(&pane).is_empty());
        pane.fixture_output(b"\x1b_Ga=d,d=I,i=11\x1b\\");
        assert!(visible(&mirror).is_empty());
    }

    #[test]
    fn frame_patches_compose_on_a_base_and_release_storage_when_deleted() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        pane.fixture_output(QUAD);
        pane.fixture_output(
            b"\x1b_Ga=f,i=1,f=24,s=1,v=1,c=1,x=1,y=0,m=1;AA\x1b\\\x1b_Gm=0;D/\x1b\\",
        );
        pane.fixture_output(b"\x1b_Ga=a,i=1,c=2\x1b\\");
        let patch = &visible(&pane)[0];
        assert_eq!(
            &patch.texture.as_bytes(0).unwrap()[..8],
            &[0, 0, 255, 255, 255, 0, 0, 255]
        );
        pane.fixture_output(b"\x1b_Ga=c,i=1,r=1,c=2,X=1,Y=1,w=1,h=1,x=0,y=0,C=1\x1b\\");
        assert_eq!(
            &visible(&pane)[0].texture.as_bytes(0).unwrap()[..4],
            &[0, 255, 255, 255]
        );
        pane.fixture_output(b"\x1b_Ga=d,d=f,i=1,r=1\x1b\\");
        assert_eq!(
            pane.inner.lock().unwrap().processor.images.bitmaps[&(false, 1)].bytes,
            16
        );
        pane.fixture_output(b"\x1b_Ga=d,d=F,i=1,r=1\x1b\\");
        assert!(visible(&pane).is_empty());
    }

    #[test]
    fn native_pixels_offsets_source_crop_and_cursor_wrap_are_independent() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        pane.fixture_output(
            b"\x1b_Ga=T,f=24,s=2,v=2,i=7,x=1,w=4,X=1,Y=2,C=1;/wAAAP8AAAD///8A\x1b\\",
        );
        let p = &visible(&pane)[0].place;
        assert_eq!(p.layout.source, [1, 0, 1, 2]);
        assert_eq!(p.layout.inset, (1. / 9., 2. / 20.));
        assert_eq!(p.layout.extent, (1. / 9., 2. / 20.));
        pane.fixture_output(b"\x1b[1;93H");
        pane.fixture_output(QUAD);
        assert_eq!(
            pane.inner.lock().unwrap().term.grid().cursor.point,
            TermPoint::new(Line(4), Column(0))
        );
    }

    #[test]
    fn local_capability_query_responds_once_and_does_not_create_placements() {
        let (pane, mut wire) = TerminalPane::fixture_focus();
        let query = b"\x1b_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\x1b\\";
        pane.fixture_output(query);
        pane.expect_input(&mut wire, &[]);
        let replies = pane.record_queries(test_grid(80, 24));
        pane.fixture_output(query);
        pane.fixture_output(b"\x1b_Gi=32,s=1,v=1,a=q,t=d,f=24,q=2;AAAA\x1b\\");
        assert_eq!(*replies.lock().unwrap(), b"\x1b_Gi=31;OK\x1b\\");
        assert!(visible(&pane).is_empty());
    }

    #[test]
    fn virtual_placeholders_and_marks_do_not_shift_the_next_glyph() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        pane.fixture_output("\u{10eeee}\u{305}\u{305}x".as_bytes());
        let (rows, ..) = pane.snapshot_lines(FugueTheme::default_light(), Default::default());
        assert_eq!(rows[0].cells[0].ch, '\0');
        assert!(!rows[0].cells[0].wide_spacer);
        assert!(rows[0].clusters.is_empty());
        assert_eq!(rows[0].cells[1].ch, 'x');
    }

    #[test]
    fn png_with_alpha_decodes_into_bgra() {
        use image::ImageEncoder;
        let mut png = Vec::new();
        image::codecs::png::PngEncoder::new(&mut png)
            .write_image(&[1, 2, 3, 127], 1, 1, image::ExtendedColorType::Rgba8)
            .unwrap();
        let cmd = Command {
            format: 100,
            data: STANDARD.encode(png).into_bytes(),
            ..Default::default()
        };
        assert_eq!(cmd.bitmap().unwrap().into_raw(), [3, 2, 1, 127]);
    }
}
