//! Optional graphics extension to a VT snapshot. The first bytes are
//! exactly the existing VT stream. Only the active screen's image records
//! follow it, never the other screen, environment or a second copy of text.
//! The final little-endian u64 is the length of the VT prefix.
pub const FEATURE: &str = "vt_images.v1";
const MAGIC: &[u8] = b"VTI1";
const LIMIT: usize = 72 * 1024 * 1024;

/// Bounds-checked, little-endian cursor shared by the projector and reader.
pub struct Input<'a>(pub &'a [u8]);

impl<'a> Input<'a> {
    pub fn take(&mut self, n: usize) -> Option<&'a [u8]> {
        let (part, rest) = self.0.split_at_checked(n)?;
        self.0 = rest;
        Some(part)
    }

    pub fn byte(&mut self) -> Option<u8> {
        Some(self.take(1)?[0])
    }

    pub fn u16(&mut self) -> Option<u16> {
        Some(u16::from_le_bytes(self.take(2)?.try_into().ok()?))
    }

    pub fn u32(&mut self) -> Option<u32> {
        Some(u32::from_le_bytes(self.take(4)?.try_into().ok()?))
    }

    pub fn u64(&mut self) -> Option<u64> {
        Some(u64::from_le_bytes(self.take(8)?.try_into().ok()?))
    }
}

/// Project a freshly encoded, local GHOSTSNP v1 snapshot. If the encoder
/// changes version, or the graphics budget is exceeded, retain plain VT.
pub fn append(text: &mut Vec<u8>, snapshot: &[u8], alternate: bool, rows: u16) -> bool {
    let start = text.len();
    if project(text, snapshot, u16::from(alternate), rows).is_none() {
        text.truncate(start);
        return false;
    }
    text.extend_from_slice(&(start as u64).to_le_bytes());
    true
}

fn project(out: &mut Vec<u8>, snapshot: &[u8], screen: u16, rows: u16) -> Option<()> {
    let mut input = Input(snapshot.strip_prefix(b"GHOSTSNP\x01\0")?);
    let start = out.len();
    let mut live = Vec::new();
    let mut count = None;
    let mut history_top = 0i32;
    let mut section = None;
    let mut stored = false;
    // See libghostty's snapshot/snapshot.ksy. SCREEN pages run oldest
    // first and can overlap history. HISTORY pages arrive newest first.
    loop {
        let tag = input.u16()?;
        let len = input.u32()?;
        input.take(4)?; // CRC of records just produced by our encoder.
        let mut body = Input(input.take(len as usize)?);
        match tag {
            2 | 4 => {
                section = (body.u16()? == screen).then_some(tag);
                if section == Some(2) {
                    count = Some(body.u16()?);
                }
            }
            3 if section.is_some() => {
                body.u16()?; // columns
                let height = i32::from(body.u16()?);
                if height == 0 {
                    return None;
                }
                if section == Some(2) {
                    if live.len() >= usize::from(count?) {
                        return None;
                    }
                    live.push(height);
                }
                history_top = history_top.checked_sub(height)?;
            }
            8..=10 => {
                let record = body.0;
                if body.u16()? != screen {
                    continue;
                }
                if tag == 8 {
                    if stored || live.is_empty() || live.len() != usize::from(count?) {
                        return None;
                    }
                    stored = true;
                    history_top = history_top.checked_add(i32::from(rows))?;
                    if history_top > 0 {
                        return None;
                    }
                    out.extend_from_slice(MAGIC);
                    out.extend_from_slice(&screen.to_le_bytes());
                    out.extend_from_slice(&count?.to_le_bytes());
                    let mut top = history_top;
                    for &height in &live {
                        out.extend_from_slice(&top.to_le_bytes());
                        top = top.checked_add(height)?;
                    }
                }
                if !stored || out.len() - start + 10 + record.len() > LIMIT {
                    return None;
                }
                out.extend_from_slice(&tag.to_le_bytes());
                out.extend_from_slice(&len.to_le_bytes());
                if tag == 10 {
                    out.extend_from_slice(&history_top.to_le_bytes());
                }
                out.extend_from_slice(record);
            }
            6 => return stored.then_some(()),
            _ => (),
        }
    }
}

pub fn split(bytes: &[u8]) -> Option<(&[u8], &[u8])> {
    let (data, tail) = bytes.split_at_checked(bytes.len().checked_sub(8)?)?;
    let n = usize::try_from(Input(tail).u64()?).ok()?;
    let (text, images) = data.split_at_checked(n)?;
    if images.len() > LIMIT {
        return None;
    }
    Some((text, images.strip_prefix(MAGIC)?))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn record(out: &mut Vec<u8>, tag: u16, payload: &[u8]) {
        out.extend_from_slice(&tag.to_le_bytes());
        out.extend_from_slice(&(payload.len() as u32).to_le_bytes());
        out.extend_from_slice(&[0; 4]);
        out.extend_from_slice(payload);
    }

    #[test]
    fn projects_only_active_graphics_with_signed_page_origins() {
        let mut source = b"GHOSTSNP\x01\0".to_vec();
        record(&mut source, 2, &[0, 0, 2, 0]);
        record(&mut source, 3, &[80, 0, 18, 0]);
        record(&mut source, 3, &[80, 0, 9, 0]);
        record(&mut source, 8, &[0, 0, 32]);
        record(&mut source, 2, &[1, 0, 1, 0]);
        record(&mut source, 3, &[80, 0, 24, 0]);
        record(&mut source, 8, &[1, 0, 65]);
        record(&mut source, 5, &[]);
        record(&mut source, 9, &[1, 0, 66]);
        record(&mut source, 4, &[0, 0]);
        record(&mut source, 3, &[80, 0, 31, 0]);
        record(&mut source, 10, &[0, 0, 33]);
        record(&mut source, 6, &[]);
        let mut text = b"vt".to_vec();
        assert!(append(&mut text, &source, false, 24));
        let (vt, graphics) = split(&text).unwrap();
        assert_eq!(vt, b"vt");
        let mut r = Input(graphics);
        assert_eq!((r.u16(), r.u16()), (Some(0), Some(2)));
        assert_eq!(r.u32().unwrap() as i32, -3);
        assert_eq!(r.u32(), Some(15));
        assert_eq!(
            (r.u16(), r.u32(), r.take(3)),
            (Some(8), Some(3), Some(&[0, 0, 32][..]))
        );
        assert_eq!((r.u16(), r.u32()), (Some(10), Some(3)));
        assert_eq!(r.u32().unwrap() as i32, -34);
        assert_eq!(r.take(3), Some(&[0, 0, 33][..]));
        assert!(r.0.is_empty());
    }

    #[test]
    fn incomplete_or_different_versions_fall_back_without_touching_vt() {
        let mut text = b"vt".to_vec();
        for raw in [
            &b"GHOSTSNP\x02\0"[..],
            b"GHOSTSNP\x01\0\x08",
            b"GHOSTSNP\x01\0\x06\0\0\0\0\0\0\0\0\0",
        ] {
            assert!(!append(&mut text, raw, false, 24));
            assert_eq!(text, b"vt");
        }
        assert!(split(&[255; 24]).is_none());
    }
}
