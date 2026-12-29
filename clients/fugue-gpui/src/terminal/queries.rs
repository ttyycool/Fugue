//! Replies belong to the local PTY. Server snapshots and mirrors only
//! render output. They must never echo queries back as keystrokes.
use super::*;
use alacritty_terminal::vte::ansi::Rgb;
use alacritty_terminal::vte::Params;

type FormatColor = Arc<dyn Fn(Rgb) -> String + Send + Sync>;

pub(super) struct Replies {
    send: Box<dyn Fn(&[u8]) + Send + Sync>,
    size: PtySizePayload,
    theme: FugueTheme,
    report_resize: bool,
    colors: Vec<(usize, FormatColor)>,
}

#[derive(Clone, Copy)]
pub(super) enum Command {
    CellSize,
    Report(bool),
    Reset,
    Color,
}

impl Command {
    pub fn parse(params: &Params, prefix: &[u8], action: char) -> Option<Self> {
        match (prefix, action) {
            (b"", 't') if params.iter().next() == Some(&[16][..]) => Some(Self::CellSize),
            (b"?", 'h' | 'l') if params.iter().any(|p| p == [2048]) => {
                Some(Self::Report(action == 'h'))
            }
            _ => None,
        }
    }
}

impl Replies {
    pub fn new(
        size: PtySizePayload,
        theme: FugueTheme,
        send: impl Fn(&[u8]) + Send + Sync + 'static,
    ) -> Self {
        Self {
            send: Box::new(send),
            size,
            theme,
            report_resize: false,
            colors: Vec::new(),
        }
    }

    #[cfg(test)]
    pub fn recording(send: impl Fn(&[u8]) + Send + Sync + 'static) -> Self {
        Self::new(test_grid(80, 24), FugueTheme::default_light().clone(), send)
    }

    fn pixels(&self) -> (u64, u64) {
        let s = self.size;
        (
            u64::from(s.rows) * u64::from(s.cell_height),
            u64::from(s.cols) * u64::from(s.cell_width),
        )
    }

    fn report(&self) {
        let (h, w) = self.pixels();
        (self.send)(format!("\x1b[48;{};{};{h};{w}t", self.size.rows, self.size.cols).as_bytes());
    }

    pub fn resize(&mut self, size: PtySizePayload) {
        if self.size != size {
            self.size = size;
            if self.report_resize {
                self.report();
            }
        }
    }

    pub fn event(&mut self, event: TermEvent) {
        match event {
            // Alacritty does not implement in-band resize notifications. Replace
            // its unsupported-mode response, never append a second response.
            TermEvent::PtyWrite(s) if s == "\x1b[?2048;0$y" => {
                (self.send)(if self.report_resize {
                    b"\x1b[?2048;1$y"
                } else {
                    b"\x1b[?2048;2$y"
                });
            }
            TermEvent::PtyWrite(s) => (self.send)(s.as_bytes()),
            TermEvent::TextAreaSizeRequest(_) => {
                // The library formatter multiplies two u16 values. Keep the
                // measured backing-pixel extent even for very large grids.
                let (h, w) = self.pixels();
                (self.send)(format!("\x1b[4;{h};{w}t").as_bytes());
            }
            TermEvent::ColorRequest(index, format) => self.colors.push((index, format)),
            _ => {}
        }
    }

    pub fn command(&mut self, cmd: Command) {
        match cmd {
            Command::CellSize => {
                let s = self.size;
                (self.send)(format!("\x1b[6;{};{}t", s.cell_height, s.cell_width).as_bytes());
            }
            Command::Report(enabled) => {
                self.report_resize = enabled;
                if enabled {
                    self.report();
                }
            }
            Command::Reset => {
                self.report_resize = false;
                self.colors.clear();
            }
            Command::Color => {}
        }
    }

    // Call after the VT parser has applied preceding OSC changes. Its event
    // callback runs inside advance() and must not try to re-lock the terminal.
    fn finish_colors(&mut self, term: &Term<TermEventProxy>) {
        for (index, format) in self.colors.drain(..) {
            let color = match index {
                0..=255 => self.theme.ansi_256(index as u8),
                i if i == NamedColor::Foreground as usize => self.theme.foreground,
                i if i == NamedColor::Background as usize => self.theme.background,
                i if i == NamedColor::Cursor as usize => self.theme.cursor,
                _ => continue,
            };
            let value = term.colors()[index].unwrap_or_else(|| {
                let rgb = color.to_rgb();
                let byte = |v: f32| (255. * v).round() as u8;
                Rgb {
                    r: byte(rgb.r),
                    g: byte(rgb.g),
                    b: byte(rgb.b),
                }
            });
            (self.send)(format(value).as_bytes());
        }
    }
}

impl TermEventProxy {
    pub(super) fn with_replies(&self, f: impl FnOnce(&mut Replies)) {
        if let Some(replies) = self.reply_tx.lock().unwrap().as_mut() {
            f(replies)
        }
    }

    pub(super) fn finish_queries(&self, term: &Term<TermEventProxy>, command: Option<Command>) {
        self.with_replies(|replies| {
            replies.finish_colors(term);
            if let Some(command) = command {
                replies.command(command);
            }
        });
    }

    pub(super) fn set_theme(&self, theme: &FugueTheme) {
        self.with_replies(|reply| reply.theme = theme.clone());
    }
}

#[cfg(any(test, feature = "visual-tests"))]
impl TerminalPane {
    /// Build a fresh VT with a local response sink. No writes to a real shell.
    pub(crate) fn record_queries(&self, size: PtySizePayload) -> Arc<Mutex<Vec<u8>>> {
        let bytes = Arc::new(Mutex::new(Vec::new()));
        let sink = bytes.clone();
        let replies = Replies::new(size, FugueTheme::default_light().clone(), move |b| {
            sink.lock().unwrap().extend_from_slice(b)
        });
        let proxy = TermEventProxy {
            title: Default::default(),
            dirty_rev: Default::default(),
            reply_tx: Arc::new(Mutex::new(Some(replies))),
        };
        let mut guard = self.inner.lock().unwrap();
        guard.replace_screen();
        guard.cols = size.cols;
        guard.rows = size.rows;
        guard.term = Term::new(
            terminal_config(),
            &TermSize {
                cols: size.cols.into(),
                rows: size.rows.into(),
            },
            proxy.clone(),
        );
        guard.processor = Processor::new();
        guard.processor.reply = Some(proxy);
        guard.clear_readers();
        bytes
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn native_cell_geometry_and_pixel_only_resizes_match_terminal_tests() {
        let (pane, mut wire) = TerminalPane::fixture_focus();
        let size = measured_grid(360., 93., (14., 28.), 1.);
        let bytes = pane.record_queries(size);
        let take = || std::mem::take(&mut *bytes.lock().unwrap());
        let resize = |w, h| {
            let proxy = pane.inner.lock().unwrap().processor.reply.clone().unwrap();
            proxy.with_replies(|q| {
                q.resize(PtySizePayload {
                    cell_width: w,
                    cell_height: h,
                    ..size
                })
            });
        };
        pane.fixture_output(b"\x1b[16t\x1b[14t\x1b[18t");
        assert_eq!(take(), b"\x1b[6;28;14t\x1b[4;2604;5040t\x1b[8;93;360t");
        resize(16, 32);
        for b in b"\x1b[16t\x1b[14t\x1b[?2048$p\x1b[?2048h\x1b[?2048$p" {
            pane.fixture_output(&[*b]);
        }
        assert_eq!(
            take(),
            b"\x1b[6;32;16t\x1b[4;2976;5760t\x1b[?2048;2$y\x1b[48;93;360;2976;5760t\x1b[?2048;1$y"
        );
        resize(16, 32);
        resize(14, 28);
        assert_eq!(take(), b"\x1b[48;93;360;2604;5040t");
        pane.fixture_output(b"\x1b[?2048l");
        resize(16, 32);
        assert!(take().is_empty());
        pane.fixture_output(b"\x1b[?2048h\x1bc");
        assert_eq!(take(), b"\x1b[48;93;360;2976;5760t");
        resize(14, 28);
        assert!(take().is_empty());
        pane.expect_input(&mut wire, &[]);
    }

    #[test]
    fn colors_follow_program_overrides_then_reveal_the_active_theme() {
        let (pane, _) = TerminalPane::fixture_focus();
        let bytes = pane.record_queries(test_grid(80, 24));
        let theme = FugueTheme::default_dark();
        let take = || std::mem::take(&mut *bytes.lock().unwrap());
        let query = b"\x1b]10;?\x07\x1b]11;?\x1b\\\x1b]4;1;?;235;?\x07\x1b]12;?\x07";
        pane.fixture_output(query);
        let light = take();
        assert!(light.starts_with(b"\x1b]10;rgb:"));
        pane.fixture_output(b"\x1b]10;#cdefab\x07\x1b]11;#082244\x07\x1b]4;1;#ef0a91;235;#041213\x07\x1b]12;#abcdef\x07");
        pane.inner
            .lock()
            .unwrap()
            .processor
            .reply
            .as_ref()
            .unwrap()
            .set_theme(theme);
        for b in query {
            pane.fixture_output(&[*b]);
        }
        assert_eq!(take(),b"\x1b]10;rgb:cdcd/efef/abab\x07\x1b]11;rgb:0808/2222/4444\x1b\\\x1b]4;1;rgb:efef/0a0a/9191\x07\x1b]4;235;rgb:0404/1212/1313\x07\x1b]12;rgb:abab/cdcd/efef\x07");
        pane.fixture_output(b"A\x1b[31mB\x1b[38;5;235mC");
        let snapshot = || {
            pane.snapshot_lines(
                theme,
                crate::terminal_colors::TerminalColors {
                    contrast: false,
                    ..Default::default()
                },
            )
            .0
            .remove(0)
            .cells
        };
        let cells = snapshot();
        assert_eq!(cells[0].bg, Some(rgb(0x082244).into()));
        assert_eq!(cells[0].fg, Hsla::from(rgb(0xcdefab)));
        assert_eq!(cells[1].fg, Hsla::from(rgb(0xef0a91)));
        assert_eq!(cells[2].fg, Hsla::from(rgb(0x041213)));
        pane.fixture_output(b"\x1b]110\x07\x1b]111\x07\x1b]104\x07\x1b]112\x07");
        pane.fixture_output(query);
        let dark = take();
        assert!(!dark.is_empty() && dark != light);
        let cells = snapshot();
        assert!(cells[0].bg.is_none());
        assert_eq!(cells[1].fg, theme.ansi[1]);
        assert_eq!(cells[2].fg, theme.ansi_256(235));
    }

    #[test]
    fn mixed_query_order_and_server_silence() {
        let (pane, mut wire) = TerminalPane::fixture_focus();
        let batch=b"\x1b[5n\x1b[16t\x1b[?u\x1b[14t\x1b[18t\x1b]10;#101010\x07\x1b]10;?\x07\x1b]10;#ababab\x07\x1b]10;?\x07";
        pane.fixture_output(batch);
        pane.fixture_output(b"\x1b[?2048h");
        pane.expect_input(&mut wire, &[]);
        let bytes = pane.record_queries(test_grid(80, 24));
        pane.fixture_output(batch);
        assert_eq!(*bytes.lock().unwrap(), b"\x1b[0n\x1b[6;20;9t\x1b[?0u\x1b[4;480;720t\x1b[8;24;80t\x1b]10;rgb:1010/1010/1010\x07\x1b]10;rgb:abab/abab/abab\x07");
    }
}
