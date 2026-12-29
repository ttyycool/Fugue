//! Images and placements are reconstructed separately from terminal text.
//! No cursor motion, query responses or filesystem operations occur here.
use super::*;
use fugue_protocol::vt_images::Input;

struct Frame<'a> {
    gap: u32,
    len: usize,
    data: Option<&'a [u8]>,
}

struct Stored<'a> {
    id: u32,
    width: u32,
    height: u32,
    anonymous: bool,
    channels: usize,
    mode: u8,
    current: usize,
    completed: u32,
    limit: u32,
    frames: Vec<Frame<'a>>,
}

impl<'a> Stored<'a> {
    fn read(input: &mut Input<'a>) -> Option<Self> {
        let id = input.u32()?;
        input.u32()?; // image number
        let width = input.u32()?;
        let height = input.u32()?;
        let channels = match input.byte()? {
            0 => 3,
            1 => 4,
            3 => 2,
            4 => 1,
            _ => return None,
        };
        let anonymous = input.byte()? & 2 != 0;
        let len = usize::try_from(input.u64()?).ok()?;
        let mut image = Self {
            id,
            width,
            height,
            channels,
            anonymous,
            mode: 0,
            current: 0,
            completed: 0,
            limit: 0,
            frames: vec![Frame {
                gap: 0,
                len,
                data: None,
            }],
        };
        if input.byte()? != 0 {
            image.mode = input.byte()?;
            image.limit = input.u32()?;
            image.completed = input.u32()?;
            image.current = input.u32()? as usize;
            image.frames[0].gap = input.u32()?;
            let n = input.u32()? as usize;
            if n >= animation::MAX_FRAMES {
                return None;
            }
            for _ in 0..n {
                image.frames.push(Frame {
                    gap: input.u32()?,
                    len: usize::try_from(input.u64()?).ok()?,
                    data: None,
                });
            }
        }
        Some(image)
    }

    fn bitmap(self, free: usize) -> Option<Bitmap> {
        let size = bitmap_size(self.width, self.height)?;
        let bytes = size.checked_mul(self.frames.len())?;
        if bytes > free {
            return None;
        }
        let mut decoded = Vec::with_capacity(self.frames.len());
        for (i, frame) in self.frames.into_iter().enumerate() {
            let channels = if i == 0 { self.channels } else { 4 };
            let data = frame.data?;
            if data.len() != size / 4 * channels {
                return None;
            }
            let mut pixels = image::RgbaImage::new(self.width, self.height);
            for (out, pixel) in pixels.pixels_mut().zip(data.chunks_exact(channels)) {
                *out = image::Rgba(match pixel {
                    [r, g, b, a] => [*b, *g, *r, *a],
                    [r, g, b] => [*b, *g, *r, 255],
                    [v, a] => [*v, *v, *v, *a],
                    [v] => [*v, *v, *v, 255],
                    _ => return None,
                });
            }
            decoded.push((pixels, frame.gap));
        }
        Some(Bitmap {
            width: self.width,
            height: self.height,
            bytes,
            anonymous: self.anonymous,
            frames: animation::Frames::restored(
                decoded,
                self.mode,
                self.current,
                self.completed,
                self.limit,
            )?,
        })
    }
}

struct Pin {
    cmd: Command,
    col: usize,
    row: i32,
}

fn pins(
    input: &mut Input<'_>,
    n: u32,
    pages: &[i32],
    page: Option<i32>,
    out: &mut Vec<Pin>,
) -> Option<()> {
    if n > 65536 {
        return None;
    }
    for _ in 0..n {
        let id = input.u32()?;
        let tag = input.byte()?;
        let placement = input.u32()?;
        match input.byte()? {
            0 => (),
            // A virtual or relative placement has no absolute grid pin.
            1 => {
                input.take(36)?;
                continue;
            }
            2 => {
                input.take(17 + 36)?;
                continue;
            }
            _ => return None,
        }
        let top = match page {
            Some(top) => top,
            None => *pages.get(input.u16()? as usize)?,
        };
        let row = top.checked_add(i32::from(input.u16()?))?;
        let col = input.u16()? as usize;
        let cmd = Command {
            id,
            placement: if tag == 1 { placement } else { 0 },
            upper_x: input.u32()?,
            upper_y: input.u32()?,
            x: input.u32()?,
            y: input.u32()?,
            w: input.u32()?,
            h: input.u32()?,
            cols: input.u32()?,
            rows: input.u32()?,
            z: input.u32()? as i32,
            ..Default::default()
        };
        if out.len() < MAX_ENTRIES {
            out.push(Pin { cmd, col, row });
        }
    }
    Some(())
}

// A load that already received some complete direct-transfer chunks can
// resume when the first post-snapshot output arrives.
fn pending(input: &mut Input<'_>) -> Option<Command> {
    let mut cmd = Command {
        action: b't',
        id: input.u32()?,
        ..Default::default()
    };
    input.u32()?;
    cmd.width = input.u32()?;
    cmd.height = input.u32()?;
    cmd.format = match input.byte()? {
        0 => 24,
        1 => 32,
        2 => 100,
        _ => return None,
    };
    cmd.compressed = input.byte()? == 1;
    input.byte()?; // flags
    cmd.quiet = input.byte()?.into();
    input.take(16)?; // response identifiers
    if input.byte()? != 0 {
        cmd.action = b'T';
        input.take(8)?;
        cmd.placement = input.u32()?;
        cmd.x = input.u32()?;
        cmd.y = input.u32()?;
        cmd.w = input.u32()?;
        cmd.h = input.u32()?;
        cmd.upper_x = input.u32()?;
        cmd.upper_y = input.u32()?;
        cmd.cols = input.u32()?;
        cmd.rows = input.u32()?;
        cmd.stay = input.byte()? == 1;
        if input.byte()? != 0 || input.u32()? != 0 {
            return None;
        }
        input.take(12)?;
        cmd.z = input.u32()? as i32;
    }
    if input.byte()? != 0 {
        cmd.action = b'f';
        input.byte()?;
        if input.byte()? != 0 {
            return None;
        }
        input.take(16)?;
        cmd.id = input.u32()?;
        input.take(8 + 2 + 4)?;
        cmd.x = input.u32()?;
        cmd.y = input.u32()?;
        cmd.cols = input.u32()?;
        cmd.rows = input.u32()?;
        cmd.z = input.u32()? as i32;
        cmd.upper_x = input.byte()?.into();
        cmd.upper_y = input.u32()?;
    }
    let len = input.u32()? as usize;
    if len > MAX_BODY {
        return None;
    }
    cmd.prefix = input.take(len)?.to_vec();
    Some(cmd)
}

impl Images {
    pub(in crate::terminal) fn restore(&mut self, term: &Term<TermEventProxy>, data: &[u8]) {
        let alternate = term.mode().contains(TermMode::ALT_SCREEN);
        let history = term.grid().history_size() as i32;
        if let Some(restored) = Self::decode(
            data,
            alternate,
            history,
            term.columns(),
            term.screen_lines(),
            self.cell,
        ) {
            *self = restored;
        }
    }

    fn decode(
        data: &[u8],
        alternate: bool,
        history: i32,
        columns: usize,
        rows: usize,
        cell: Option<(u32, u32)>,
    ) -> Option<Self> {
        let mut input = Input(data);
        let key = input.u16()?;
        if key != u16::from(alternate) {
            return None;
        }
        let count = input.u16()?;
        let pages = (0..count)
            .map(|_| Some(input.u32()? as i32))
            .collect::<Option<Vec<_>>>()?;
        let mut images = Self {
            cell,
            ..Default::default()
        };
        let mut stored = HashMap::<u32, Stored>::new();
        let mut pins_by_page = Vec::new();
        let mut header = false;
        while !input.0.is_empty() {
            let tag = input.u16()?;
            let len = input.u32()? as usize;
            let top = if tag == 10 {
                Some(input.u32()? as i32)
            } else {
                None
            };
            let mut record = Input(input.take(len)?);
            if record.u16()? != key {
                return None;
            }
            match tag {
                8 if !header => {
                    header = true;
                    record.take(8)?; // next image and internal placement identifiers
                    let n = record.u32()?;
                    let placements = record.u32()?;
                    let loading = record.byte()? != 0;
                    if n as usize > MAX_ENTRIES {
                        return None;
                    }
                    for _ in 0..n {
                        let image = Stored::read(&mut record)?;
                        if stored.insert(image.id, image).is_some() {
                            return None;
                        }
                    }
                    pins(&mut record, placements, &pages, None, &mut pins_by_page)?;
                    if loading {
                        images.pending = pending(&mut record);
                        // A newer loading format cannot invalidate already
                        // completed frames in the same storage record.
                        if images.pending.is_none() {
                            continue;
                        }
                    }
                }
                9 if header => {
                    let id = record.u32()?;
                    let index = record.u32()?.checked_sub(1)? as usize;
                    let bytes = usize::try_from(record.u64()?).ok()?;
                    let frame = stored.get_mut(&id)?.frames.get_mut(index)?;
                    if frame.len != bytes || frame.data.is_some() {
                        return None;
                    }
                    frame.data = Some(record.take(bytes)?);
                }
                10 if header => {
                    let n = record.u32()?;
                    pins(&mut record, n, &pages, top, &mut pins_by_page)?;
                }
                _ => return None,
            }
            if !record.0.is_empty() {
                return None;
            }
        }
        if !header {
            return None;
        }
        let mut free = MAX_STORE;
        for (id, image) in stored {
            if let Some(bitmap) = image.bitmap(free) {
                free -= bitmap.bytes;
                images.bitmaps.insert((alternate, id), bitmap);
            }
        }
        for Pin { cmd, col, row } in pins_by_page {
            if col >= columns || row >= rows as i32 || cmd.cols > 4096 || cmd.rows > 4096 {
                continue;
            }
            let Some(bitmap) = images.bitmaps.get(&(alternate, cmd.id)) else {
                continue;
            };
            let Some(mut layout) = Layout::new(&cmd, bitmap) else {
                continue;
            };
            let (cols, height) = layout.measure(cell.unwrap_or((9, 20)));
            let row = row.checked_add(history)?;
            if cols == 0 || height == 0 || cols > 4096 || height > 4096 || row <= -(height as i32) {
                continue;
            }
            images.placements.push(Placement {
                alternate,
                id: cmd.id,
                placement: cmd.placement,
                row,
                col,
                cols,
                rows: height,
                layout,
                z: cmd.z,
            });
        }
        images.placements.sort_by_key(|p| p.z);
        images.collect();
        Some(images)
    }
}

#[cfg(any(test, feature = "visual-tests"))]
impl TerminalPane {
    /// Replay a deterministic reconnect over the recording PTY connection.
    /// The selected animation frame arrives before the root pixels.
    pub(crate) fn fixture_image_snapshot(&self, wire: &mut tokio::io::DuplexStream, seq: u64) {
        fn record(bytes: &mut Vec<u8>, tag: u16, body: &[u8]) {
            bytes.extend_from_slice(&tag.to_le_bytes());
            bytes.extend_from_slice(&(body.len() as u32).to_le_bytes());
            bytes.extend_from_slice(&[0; 4]);
            bytes.extend_from_slice(body);
        }
        fn fields(bytes: &mut Vec<u8>, values: &[u32]) {
            for n in values {
                bytes.extend_from_slice(&n.to_le_bytes());
            }
        }
        let rows = self.inner.lock().unwrap().rows;
        let mut snapshot = b"GHOSTSNP\x01\0".to_vec();
        record(&mut snapshot, 2, &[0, 0, 1, 0]);
        let mut page = vec![80, 0];
        page.extend_from_slice(&rows.to_le_bytes());
        record(&mut snapshot, 3, &page);
        let mut storage = vec![0, 0];
        fields(&mut storage, &[2, 1, 1, 1]);
        storage.push(0); // no pending transmission
        fields(&mut storage, &[8, 0, 1, 1]);
        storage.extend_from_slice(&[1, 0]); // RGBA
        storage.extend_from_slice(&4u64.to_le_bytes());
        storage.extend_from_slice(&[1, 0]); // animation paused at second frame
        fields(&mut storage, &[0, 0, 1, 40, 1, 40]);
        storage.extend_from_slice(&4u64.to_le_bytes());
        fields(&mut storage, &[8]);
        storage.push(1);
        fields(&mut storage, &[12]);
        storage.extend_from_slice(&[0, 0, 0, 0, 0, 0, 0]); // pinned at page 0, row 0, col 0
        fields(&mut storage, &[0, 0, 0, 0, 0, 0, 8, 4, 0]);
        record(&mut snapshot, 8, &storage);
        record(&mut snapshot, 5, &[]);
        for (n, pixels) in [(2, [255, 0, 255, 255]), (1, [255, 0, 0, 255])] {
            let mut body = vec![0, 0];
            fields(&mut body, &[8, n]);
            body.extend_from_slice(&4u64.to_le_bytes());
            body.extend_from_slice(&pixels);
            record(&mut snapshot, 9, &body);
        }
        record(&mut snapshot, 6, &[]);
        let mut vt = b"\x1b[?25l\x1b[5;1Hrestored".to_vec();
        assert!(fugue_protocol::vt_images::append(
            &mut vt, &snapshot, false, rows
        ));
        self.fixture_snapshot(
            wire,
            seq,
            &vt,
            None,
            fugue_protocol::SnapshotFormat::VtImages,
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reattach_restores_current_frame_and_cursor_then_plain_vt_clears_it() {
        let (pane, mut wire) = TerminalPane::fixture_focus();
        pane.fixture_image_snapshot(&mut wire, 11);
        let mirror = pane.mirror();
        {
            let mut inner = mirror.inner.lock().unwrap();
            let TermInner {
                term, processor, ..
            } = &mut *inner;
            assert_eq!(term.grid().cursor.point, TermPoint::new(Line(4), Column(8)));
            let mut out = Vec::new();
            processor
                .images
                .snapshot(term, 0, 24, Instant::now(), &mut out);
            assert_eq!(out.len(), 1);
            assert_eq!(
                (out[0].place.row, out[0].place.col, out[0].place.placement),
                (0, 0, 12)
            );
            assert_eq!(out[0].texture.as_bytes(0).unwrap(), &[255, 0, 255, 255]);
            assert!(out[0].next.is_none());
        }
        pane.fixture_output(b"\x1b_Ga=a,i=8,c=1,s=3,v=1\x1b\\!");
        {
            let mut inner = pane.inner.lock().unwrap();
            let TermInner {
                term, processor, ..
            } = &mut *inner;
            assert_eq!(term.grid()[Line(4)][Column(8)].c, '!');
            let mut out = Vec::new();
            processor
                .images
                .snapshot(term, 0, 24, Instant::now(), &mut out);
            assert_eq!(out[0].texture.as_bytes(0).unwrap(), &[0, 0, 255, 255]);
            assert!(out[0].next.is_some());
        }
        pane.fixture_vt_snapshot(&mut wire, 12, b"no images", None);
        assert!(!pane.inner.lock().unwrap().processor.images.active());
        pane.expect_input(&mut wire, &[]);
    }

    #[test]
    fn mismatched_screen_or_incomplete_storage_keeps_plain_text() {
        let (pane, mut wire) = TerminalPane::fixture_focus();
        for (i, screen) in [0u16, 1].into_iter().enumerate() {
            let mut data = b"textVTI1".to_vec();
            data.extend_from_slice(&screen.to_le_bytes());
            data.extend_from_slice(&[1, 0, 0, 0, 0, 0, 8, 0, 255, 255, 255, 255]);
            data.extend_from_slice(&4u64.to_le_bytes());
            pane.fixture_snapshot(
                &mut wire,
                i as u64 + 1,
                &data,
                None,
                fugue_protocol::SnapshotFormat::VtImages,
            );
            let inner = pane.inner.lock().unwrap();
            assert!(!inner.processor.images.active());
            assert_eq!(inner.term.grid().cursor.point.column, Column(4));
        }
    }
}
