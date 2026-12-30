//! Windows' console (ConPTY), so that a terminal can be closed at any moment.
//!
//! portable-pty opens the console with `PSEUDOCONSOLE_INHERIT_CURSOR`: its host process first asks
//! where the cursor is (`ESC [ 6 n`), and does nothing else, not even end, until it is told. A
//! terminal closed before its answer came would keep that process for ever, and with it
//! `ClosePseudoConsole`, which waits for it. Hence:
//!
//! - [`ConsoleInput`] answers itself when it is let go without the answer.
//! - [`ConsoleMaster`] closes the console on a thread of its own: also with an answer, the call
//!   takes as long as the console's programs take to end.

use std::io::{self, Write};

/// What the console is told when its terminal is closed before it answered: the top left corner.
const AT_TOP_LEFT: &[u8] = b"\x1b[1;1R";

/// Whether `data` has a cursor position in it (`ESC [ row ; column R`).
fn tells_the_cursor(data: &[u8]) -> bool {
    data.windows(2).enumerate().filter(|(_, start)| *start == b"\x1b[").any(|(at, _)| {
        let rest = &data[at + 2..];
        let numbers = rest.iter().take_while(|b| b.is_ascii_digit() || **b == b';').count();
        numbers > 0 && rest.get(numbers) == Some(&b'R')
    })
}

/// The console's input.
pub(crate) struct ConsoleInput<W: Write> {
    pipe: W,
    told: bool,
}

impl<W: Write> ConsoleInput<W> {
    pub(crate) fn new(pipe: W) -> Self {
        Self { pipe, told: false }
    }
}

impl<W: Write> Write for ConsoleInput<W> {
    fn write(&mut self, data: &[u8]) -> io::Result<usize> {
        let written = self.pipe.write(data)?;
        self.told = self.told || tells_the_cursor(&data[..written]);
        Ok(written)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.pipe.flush()
    }
}

impl<W: Write> Drop for ConsoleInput<W> {
    fn drop(&mut self) {
        if !self.told {
            let _ = self.pipe.write_all(AT_TOP_LEFT);
        }
    }
}

/// The console itself.
#[cfg(windows)]
pub(crate) struct ConsoleMaster(Option<Box<dyn portable_pty::MasterPty + Send>>);

#[cfg(windows)]
impl ConsoleMaster {
    pub(crate) fn new(master: Box<dyn portable_pty::MasterPty + Send>) -> Self {
        Self(Some(master))
    }

    fn open(&self) -> anyhow::Result<&(dyn portable_pty::MasterPty + Send)> {
        self.0.as_deref().ok_or_else(|| anyhow::anyhow!("the console is closed"))
    }
}

#[cfg(windows)]
impl portable_pty::MasterPty for ConsoleMaster {
    fn resize(&self, size: portable_pty::PtySize) -> anyhow::Result<()> {
        self.open()?.resize(size)
    }

    fn get_size(&self) -> anyhow::Result<portable_pty::PtySize> {
        self.open()?.get_size()
    }

    fn try_clone_reader(&self) -> anyhow::Result<Box<dyn io::Read + Send>> {
        self.open()?.try_clone_reader()
    }

    fn take_writer(&self) -> anyhow::Result<Box<dyn Write + Send>> {
        self.open()?.take_writer()
    }
}

#[cfg(windows)]
impl Drop for ConsoleMaster {
    fn drop(&mut self) {
        if let Some(master) = self.0.take() {
            let _ = std::thread::Builder::new().name("console-close".into()).spawn(move || drop(master));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{Arc, Mutex};

    #[derive(Clone, Default)]
    struct Pipe(Arc<Mutex<Vec<u8>>>);
    impl Write for Pipe {
        fn write(&mut self, data: &[u8]) -> io::Result<usize> {
            self.0.lock().unwrap().extend_from_slice(data);
            Ok(data.len())
        }
        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }

    fn after_closing(typed: &[&[u8]]) -> Vec<u8> {
        let pipe = Pipe::default();
        let mut input = ConsoleInput::new(pipe.clone());
        for data in typed {
            input.write_all(data).unwrap();
        }
        drop(input);
        let written = pipe.0.lock().unwrap().clone();
        written
    }

    #[test]
    fn a_console_that_was_not_told_where_the_cursor_is_is_told_when_it_closes() {
        assert_eq!(after_closing(&[]), b"\x1b[1;1R");
        assert_eq!(after_closing(&[b"ls\r", b"\x1b[A\x1b[?1;2c"]), b"ls\r\x1b[A\x1b[?1;2c\x1b[1;1R");
    }

    #[test]
    fn one_that_was_told_is_not_told_again() {
        assert_eq!(after_closing(&[b"\x1b[1;1R", b"ls\r"]), b"\x1b[1;1Rls\r");
        assert_eq!(after_closing(&[b"\x1b[?1;2c\x1b[24;80R"]), b"\x1b[?1;2c\x1b[24;80R");
    }
}
