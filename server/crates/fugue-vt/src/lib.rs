mod png_decoder;

use std::ffi::{c_char, c_int, c_void};
use std::ptr::NonNull;
use std::slice;
use thiserror::Error;

#[repr(C)]
struct FugueVtTerminal {
    _private: [u8; 0],
}

type FugueVtEventFn =
    extern "C" fn(ctx: *mut c_void, kind: c_int, data: *const u8, len: usize);
type FugueVtStatusFn = extern "C" fn(
    ctx: *mut c_void,
    state: c_int,
    kind: c_int,
    progress: c_int,
    id: *const c_char,
    id_len: usize,
    app: *const c_char,
    app_len: usize,
    message: *const c_char,
    message_len: usize,
    title: *const c_char,
    title_len: usize,
);
type FugueVtNotificationFn = extern "C" fn(
    ctx: *mut c_void,
    title: *const u8,
    title_len: usize,
    body: *const u8,
    body_len: usize,
);

extern "C" {
    fn fugue_vt_new(cols: u16, rows: u16, scrollback_max_bytes: usize) -> *mut FugueVtTerminal;
    fn fugue_vt_free(t: *mut FugueVtTerminal);
    fn fugue_vt_set_callbacks(
        t: *mut FugueVtTerminal,
        ctx: *mut c_void,
        event_fn: Option<FugueVtEventFn>,
        status_fn: Option<FugueVtStatusFn>,
        notification_fn: Option<FugueVtNotificationFn>,
    );
    fn fugue_vt_write(t: *mut FugueVtTerminal, data: *const u8, len: usize);
    fn fugue_vt_resize(
        t: *mut FugueVtTerminal,
        cols: u16,
        rows: u16,
        cell_w: u32,
        cell_h: u32,
    ) -> bool;
    fn fugue_vt_reset(t: *mut FugueVtTerminal);
    fn fugue_vt_dimensions(t: *mut FugueVtTerminal, cols_out: *mut u16, rows_out: *mut u16) -> bool;
    fn fugue_vt_is_alt_screen(t: *mut FugueVtTerminal) -> bool;
    fn fugue_vt_has_graphics(t: *mut FugueVtTerminal) -> bool;
    fn fugue_vt_bracketed_paste(t: *mut FugueVtTerminal) -> bool;
    fn fugue_vt_encode_paste(
        t: *mut FugueVtTerminal,
        data: *const u8,
        len: usize,
        out: *mut u8,
        capacity: usize,
        out_len: *mut usize,
    ) -> c_int;
    fn fugue_vt_snapshot_encode(
        t: *mut FugueVtTerminal,
        out_ptr: *mut *mut u8,
        out_len: *mut usize,
    ) -> c_int;
    fn fugue_vt_snapshot_decode(data: *const u8, len: usize) -> *mut FugueVtTerminal;
    fn fugue_vt_format(
        t: *mut FugueVtTerminal,
        format_kind: c_int,
        trim: bool,
        unwrap: bool,
        out_ptr: *mut *mut u8,
        out_len: *mut usize,
    ) -> c_int;
    fn fugue_vt_viewport_plain(
        t: *mut FugueVtTerminal,
        trim: bool,
        out_ptr: *mut *mut u8,
        out_len: *mut usize,
    ) -> c_int;
    fn fugue_vt_prompt_rows(
        t: *mut FugueVtTerminal,
        out: *mut u32,
        cap: usize,
        out_len: *mut usize,
        total_out: *mut usize,
    ) -> c_int;
    fn fugue_vt_palettes(t: *mut FugueVtTerminal, current_out: *mut u8, defaults_out: *mut u8) -> c_int;
    fn fugue_vt_free_buf(ptr: *mut u8, len: usize);
}

#[derive(Debug, Error)]
pub enum VtError {
    #[error("failed to allocate libghostty-vt terminal")]
    AllocationFailed,
    #[error("libghostty-vt snapshot encode failed with code {0}")]
    SnapshotEncodeFailed(i32),
    #[error("libghostty-vt snapshot decode failed")]
    SnapshotDecodeFailed,
    #[error("libghostty-vt format failed with code {0}")]
    FormatFailed(i32),
    #[error("libghostty-vt resize failed")]
    ResizeFailed,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VtProgramStatus {
    pub state: i32,
    pub kind: i32,
    pub progress: i32,
    pub id: String,
    pub app: String,
    pub message: String,
    pub title: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VtNotification {
    pub title: String,
    pub body: String,
}

#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct VtEffects {
    pub pty_replies: Vec<Vec<u8>>,
    pub title: Option<String>,
    pub pwd: Option<String>,
    pub prompt_started: bool,
    /// The shell started a command (OSC 133;C), and one is over (OSC 133;D).
    pub command_started: bool,
    pub command_ended: bool,
    pub clipboard_writes: Vec<String>,
    pub bell_count: u32,
    pub progress_reports: Vec<(u8, i8)>,
    pub statuses: Vec<VtProgramStatus>,
    pub notifications: Vec<VtNotification>,
}

extern "C" fn collect_event(ctx: *mut c_void, kind: c_int, data: *const u8, len: usize) {
    if ctx.is_null() {
        return;
    }
    let effects = unsafe { &mut *(ctx as *mut VtEffects) };
    let slice = if data.is_null() || len == 0 {
        &[][..]
    } else {
        unsafe { slice::from_raw_parts(data, len) }
    };
    match kind {
        1 => effects.pty_replies.push(slice.to_vec()),
        2 => effects.title = Some(String::from_utf8_lossy(slice).into_owned()),
        3 => effects.pwd = Some(String::from_utf8_lossy(slice).into_owned()),
        4 => effects.prompt_started = true,
        6 => effects
            .clipboard_writes
            .push(String::from_utf8_lossy(slice).into_owned()),
        7 => effects.bell_count += 1,
        8 if slice.len() == 2 => effects.progress_reports.push((slice[0], slice[1] as i8)),
        9 => effects.command_started = true,
        10 => effects.command_ended = true,
        _ => {}
    }
}

extern "C" fn collect_status(
    ctx: *mut c_void,
    state: c_int,
    kind: c_int,
    progress: c_int,
    id: *const c_char,
    id_len: usize,
    app: *const c_char,
    app_len: usize,
    message: *const c_char,
    message_len: usize,
    title: *const c_char,
    title_len: usize,
) {
    if ctx.is_null() {
        return;
    }
    let effects = unsafe { &mut *(ctx as *mut VtEffects) };
    let to_str = |p: *const c_char, n: usize| -> String {
        if p.is_null() || n == 0 {
            String::new()
        } else {
            let bytes = unsafe { slice::from_raw_parts(p as *const u8, n) };
            String::from_utf8_lossy(bytes).into_owned()
        }
    };
    effects.statuses.push(VtProgramStatus {
        state,
        kind,
        progress,
        id: to_str(id, id_len),
        app: to_str(app, app_len),
        message: to_str(message, message_len),
        title: to_str(title, title_len),
    });
}

extern "C" fn collect_notification(
    ctx: *mut c_void,
    title: *const u8,
    title_len: usize,
    body: *const u8,
    body_len: usize,
) {
    if ctx.is_null() {
        return;
    }
    let effects = unsafe { &mut *(ctx as *mut VtEffects) };
    let t = if title.is_null() || title_len == 0 {
        String::new()
    } else {
        String::from_utf8_lossy(unsafe { slice::from_raw_parts(title, title_len) }).into_owned()
    };
    let b = if body.is_null() || body_len == 0 {
        String::new()
    } else {
        String::from_utf8_lossy(unsafe { slice::from_raw_parts(body, body_len) }).into_owned()
    };
    effects.notifications.push(VtNotification { title: t, body: b });
}

/// Thread-safe ownership wrapper around a headless `libghostty-vt` terminal.
/// Access must be synchronized externally (e.g. via `parking_lot::Mutex`).
pub struct HeadlessTerminal {
    raw: NonNull<FugueVtTerminal>,
}

// SAFETY: libghostty-vt terminal instances have no thread-local affinity as long as
// concurrent access is serialized through `&mut self` or a Mutex.
unsafe impl Send for HeadlessTerminal {}

impl HeadlessTerminal {
    pub fn new(cols: u16, rows: u16, scrollback_max_bytes: usize) -> Result<Self, VtError> {
        png_decoder::install();
        let ptr = unsafe { fugue_vt_new(cols, rows, scrollback_max_bytes) };
        let raw = NonNull::new(ptr).ok_or(VtError::AllocationFailed)?;
        Ok(Self { raw })
    }

    pub fn write(&mut self, data: &[u8]) -> VtEffects {
        let mut effects = VtEffects::default();
        if data.is_empty() {
            return effects;
        }
        let ctx = (&mut effects as *mut VtEffects) as *mut c_void;
        unsafe {
            fugue_vt_set_callbacks(
                self.raw.as_ptr(),
                ctx,
                Some(collect_event),
                Some(collect_status),
                Some(collect_notification),
            );
            fugue_vt_write(self.raw.as_ptr(), data.as_ptr(), data.len());
            fugue_vt_set_callbacks(self.raw.as_ptr(), std::ptr::null_mut(), None, None, None);
        }
        effects
    }

    pub fn resize(
        &mut self,
        cols: u16,
        rows: u16,
        cell_width: u32,
        cell_height: u32,
    ) -> Result<(), VtError> {
        let ok = unsafe { fugue_vt_resize(self.raw.as_ptr(), cols, rows, cell_width, cell_height) };
        if ok {
            Ok(())
        } else {
            Err(VtError::ResizeFailed)
        }
    }

    pub fn reset(&mut self) {
        unsafe { fugue_vt_reset(self.raw.as_ptr()) };
    }

    pub fn dimensions(&self) -> (u16, u16) {
        let mut cols = 80u16;
        let mut rows = 24u16;
        unsafe {
            fugue_vt_dimensions(self.raw.as_ptr(), &mut cols, &mut rows);
        }
        (cols, rows)
    }

    pub fn is_alt_screen(&self) -> bool {
        unsafe { fugue_vt_is_alt_screen(self.raw.as_ptr()) }
    }

    /// The active screen may have Kitty images or pending placements.
    pub fn has_graphics(&self) -> bool {
        unsafe { fugue_vt_has_graphics(self.raw.as_ptr()) }
    }

    /// True when the program in this terminal has enabled DEC mode 2004 (bracketed paste).
    pub fn bracketed_paste(&self) -> bool {
        unsafe { fugue_vt_bracketed_paste(self.raw.as_ptr()) }
    }

    /// Encodes `data` for writing to the PTY using Ghostty's paste encoder (`ghostty_paste_encode`):
    /// replaces unsafe control bytes with spaces, wraps in `ESC[200~`…`ESC[201~` when DEC mode 2004
    /// is active, or converts `\n` to `\r` otherwise.
    pub fn encode_paste(&self, data: &[u8]) -> Vec<u8> {
        if data.is_empty() {
            return Vec::new();
        }
        let mut buf = vec![0u8; data.len().saturating_add(16)];
        let mut written: usize = 0;
        let rc = unsafe {
            fugue_vt_encode_paste(
                self.raw.as_ptr(),
                data.as_ptr(),
                data.len(),
                buf.as_mut_ptr(),
                buf.len(),
                &mut written,
            )
        };
        if rc == 0 {
            buf.truncate(written);
            return buf;
        }
        if rc == 1 && written > 0 {
            buf.resize(written, 0);
            let mut retry_written: usize = 0;
            let retry = unsafe {
                fugue_vt_encode_paste(
                    self.raw.as_ptr(),
                    data.as_ptr(),
                    data.len(),
                    buf.as_mut_ptr(),
                    buf.len(),
                    &mut retry_written,
                )
            };
            if retry == 0 {
                buf.truncate(retry_written);
                return buf;
            }
        }
        data.to_vec()
    }

    /// Encode a lossless `GHOSTSNP` binary snapshot (including unfinished UTF-8/VT continuation).
    pub fn encode_snapshot(&self) -> Result<Vec<u8>, VtError> {
        let mut ptr: *mut u8 = std::ptr::null_mut();
        let mut len: usize = 0;
        let code = unsafe { fugue_vt_snapshot_encode(self.raw.as_ptr(), &mut ptr, &mut len) };
        if code != 0 {
            return Err(VtError::SnapshotEncodeFailed(code));
        }
        let out = if ptr.is_null() || len == 0 {
            Vec::new()
        } else {
            let slice = unsafe { slice::from_raw_parts(ptr, len) };
            let vec = slice.to_vec();
            unsafe { fugue_vt_free_buf(ptr, len) };
            vec
        };
        Ok(out)
    }

    /// Decode a `GHOSTSNP` binary snapshot into a fresh `HeadlessTerminal`.
    pub fn decode_snapshot(bytes: &[u8]) -> Result<Self, VtError> {
        png_decoder::install();
        let ptr = unsafe { fugue_vt_snapshot_decode(bytes.as_ptr(), bytes.len()) };
        let raw = NonNull::new(ptr).ok_or(VtError::SnapshotDecodeFailed)?;
        Ok(Self { raw })
    }

    /// Format entire scrollback + active screen as plain text.
    pub fn format_plain(&self, trim: bool, unwrap: bool) -> Result<String, VtError> {
        let bytes = self.format_raw(0, trim, unwrap)?;
        Ok(String::from_utf8_lossy(&bytes).into_owned())
    }

    /// Format terminal state as VT escape sequences (ideal for xterm.js / thin clients).
    ///
    /// The palette part is OSC 104 (back to the client's own colours) and then OSC 4 for each
    /// entry a program changed. Entries left at their defaults are not sent: the client paints
    /// them with its theme, as the app does, rather than with libghostty's built-in palette.
    pub fn format_vt(&self) -> Result<Vec<u8>, VtError> {
        let body = self.format_raw(1, false, false)?;
        let mut out = self.palette_overrides_vt();
        out.extend_from_slice(&body);
        Ok(out)
    }

    /// `format_vt` of the screen alone, without its scrollback: row `r` of the closing cursor
    /// position is then line `r` of the text. `format_vt` puts the scrollback in front and still
    /// counts the cursor from the top of the screen, so a reader of an agent's input box looked
    /// for the cursor among the scrollback's rows.
    pub fn format_screen_vt(&self) -> Result<Vec<u8>, VtError> {
        let body = self.format_raw(1, false, false)?;
        let above = self.prompt_rows().1.saturating_sub(self.dimensions().1 as usize);
        let mut start = 0;
        for _ in 0..above {
            match body[start..].iter().position(|b| *b == b'\n') {
                Some(at) => start += at + 1,
                None => break,
            }
        }
        // A style that runs on over the cut is not lost: the attributes set above it come first.
        let mut out = self.palette_overrides_vt();
        out.extend_from_slice(&open_styles(&body[..start]));
        out.extend_from_slice(&body[start..]);
        Ok(out)
    }

    /// OSC 104 and then OSC 4 for every palette entry that differs from the terminal's default.
    fn palette_overrides_vt(&self) -> Vec<u8> {
        let mut current = [0u8; 768];
        let mut defaults = [0u8; 768];
        let code = unsafe {
            fugue_vt_palettes(self.raw.as_ptr(), current.as_mut_ptr(), defaults.as_mut_ptr())
        };
        let mut out = b"\x1b]104\x07".to_vec();
        if code != 0 {
            return out;
        }
        for i in 0..256 {
            let (c, d) = (&current[i * 3..i * 3 + 3], &defaults[i * 3..i * 3 + 3]);
            if c != d {
                out.extend_from_slice(
                    format!("\x1b]4;{i};rgb:{:02x}/{:02x}/{:02x}\x07", c[0], c[1], c[2]).as_bytes(),
                );
            }
        }
        out
    }

    /// The rows where a shell prompt starts (OSC 133;A from the shell integration), counted from
    /// the top of the screen with its scrollback (0 = the oldest row), and the screen's row count.
    /// Jump to Prompt in a client that only has the VT text (`format_vt`) needs them.
    pub fn prompt_rows(&self) -> (Vec<u32>, usize) {
        let (mut len, mut total) = (0usize, 0usize);
        if unsafe { fugue_vt_prompt_rows(self.raw.as_ptr(), std::ptr::null_mut(), 0, &mut len, &mut total) } != 0 {
            return (Vec::new(), 0);
        }
        let mut rows = vec![0u32; len];
        let mut got = 0usize;
        if len > 0 && unsafe { fugue_vt_prompt_rows(self.raw.as_ptr(), rows.as_mut_ptr(), len, &mut got, &mut total) } != 0 {
            return (Vec::new(), total);
        }
        rows.truncate(got.min(len));
        (rows, total)
    }

    /// Format only the visible viewport as plain text.
    pub fn viewport_plain(&self, trim: bool) -> Result<String, VtError> {
        let mut ptr: *mut u8 = std::ptr::null_mut();
        let mut len: usize = 0;
        let code = unsafe { fugue_vt_viewport_plain(self.raw.as_ptr(), trim, &mut ptr, &mut len) };
        if code != 0 {
            return Err(VtError::FormatFailed(code));
        }
        let bytes = if ptr.is_null() || len == 0 {
            Vec::new()
        } else {
            let v = unsafe { slice::from_raw_parts(ptr, len) }.to_vec();
            unsafe { fugue_vt_free_buf(ptr, len) };
            v
        };
        Ok(String::from_utf8_lossy(&bytes).into_owned())
    }

    fn format_raw(&self, kind: c_int, trim: bool, unwrap: bool) -> Result<Vec<u8>, VtError> {
        let mut ptr: *mut u8 = std::ptr::null_mut();
        let mut len: usize = 0;
        let code = unsafe { fugue_vt_format(self.raw.as_ptr(), kind, trim, unwrap, &mut ptr, &mut len) };
        if code != 0 {
            return Err(VtError::FormatFailed(code));
        }
        if ptr.is_null() || len == 0 {
            return Ok(Vec::new());
        }
        let v = unsafe { slice::from_raw_parts(ptr, len) }.to_vec();
        unsafe { fugue_vt_free_buf(ptr, len) };
        Ok(v)
    }
}

impl Drop for HeadlessTerminal {
    fn drop(&mut self) {
        unsafe { fugue_vt_free(self.raw.as_ptr()) };
    }
}

/// The SGR sequences of `vt` after its last reset (`ESC[0m`): the style in effect at its end.
fn open_styles(vt: &[u8]) -> Vec<u8> {
    let mut open = Vec::new();
    let mut i = 0;
    while i + 1 < vt.len() {
        if vt[i] != 0x1b || vt[i + 1] != b'[' {
            i += 1;
            continue;
        }
        let Some(len) = vt[i + 2..].iter().position(|b| (0x40..=0x7e).contains(b)) else { break };
        let end = i + 2 + len;
        if vt[end] == b'm' {
            if matches!(&vt[i + 2..end], b"" | b"0") {
                open.clear();
            } else {
                open.extend_from_slice(&vt[i..=end]);
            }
        }
        i = end + 1;
    }
    open
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn snapshot_preserves_screen_and_unfinished_utf8_continuation() {
        let mut term = HeadlessTerminal::new(80, 24, 1024 * 1024).unwrap();
        // Write colored text plus the first 2 bytes of the 3-byte UTF-8 character '中' (E4 B8 AD)
        term.write(b"\x1b[32mHello Fugue\x1b[0m\r\n");
        term.write(&[0xE4, 0xB8]);

        let snap = term.encode_snapshot().unwrap();
        assert!(snap.starts_with(b"GHOSTSNP"));

        let mut restored = HeadlessTerminal::decode_snapshot(&snap).unwrap();
        // Feed the trailing byte 0xAD after restore to prove lossless parser continuation!
        restored.write(&[0xAD]);
        let plain = restored.format_plain(true, false).unwrap();
        assert!(plain.contains("Hello Fugue"), "got: {plain:?}");
        assert!(plain.contains('中'), "got: {plain:?}");
    }

    #[test]
    fn collects_osc_effects_and_dsr_reply() {
        let mut term = HeadlessTerminal::new(80, 24, 1024 * 1024).unwrap();
        let effects = term.write(b"\x1b]0;my-title\x07\x1b[6n\x07");
        assert_eq!(effects.title.as_deref(), Some("my-title"));
        assert_eq!(effects.bell_count, 1);
        assert!(
            effects.pty_replies.iter().any(|r| r.starts_with(b"\x1b[") && r.ends_with(b"R")),
            "expected CPR reply, got {:?}",
            effects.pty_replies
        );
    }

    #[test]
    fn formats_vt_and_viewport() {
        let mut term = HeadlessTerminal::new(40, 10, 1024 * 1024).unwrap();
        term.write(b"line1\r\nline2\r\n");
        let vt = term.format_vt().unwrap();
        assert!(!vt.is_empty());
        let vp = term.viewport_plain(true).unwrap();
        assert!(vp.contains("line1"));
        assert!(vp.contains("line2"));
    }

    #[test]
    fn encodes_paste_using_terminal_bracketed_paste_mode() {
        let mut term = HeadlessTerminal::new(80, 24, 1024 * 1024).unwrap();
        assert!(!term.bracketed_paste());
        assert_eq!(term.encode_paste(b""), b"");
        // Unbracketed: newlines convert to CR and unsafe control bytes become spaces.
        assert_eq!(term.encode_paste(b"hello\nworld"), b"hello\rworld");
        assert_eq!(term.encode_paste(b"a\x1bb\x03c"), b"a b c");

        // Enable DEC mode 2004 (bracketed paste).
        term.write(b"\x1b[?2004h");
        assert!(term.bracketed_paste());
        assert_eq!(
            term.encode_paste(b"line1\nline2"),
            b"\x1b[200~line1\nline2\x1b[201~"
        );
        // Escape inside text is stripped so it cannot break out of the paste frame.
        assert_eq!(
            term.encode_paste(b"try\x1b[201~inject"),
            b"\x1b[200~try [201~inject\x1b[201~"
        );

        // Disable DEC mode 2004 again.
        term.write(b"\x1b[?2004l");
        assert!(!term.bracketed_paste());
        assert_eq!(term.encode_paste(b"line1\nline2"), b"line1\rline2");
    }
}
