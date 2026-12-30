//! A program's output as it wrote it: one burst per write, not per piece the terminal hands over.
//!
//! A terminal hands its reader a program's single write in pieces: 1 KiB each on macOS (a 25 KB
//! write is 25 reads, microseconds apart). Passed on one piece at a time, each piece reaches the
//! clients (the app, Web Shell pages, remote hosts' clients) as a message of its own, and a client
//! that draws between two of them shows what a program erases and redraws half done: an Ink app such
//! as Cursor's agent erases the lines it drew and writes them all again in one write, 30 times a
//! second, without synchronized output (DEC 2026), and flickers.
//!
//! `BurstReader` reads the rest of a write before passing it on: after a full piece (the writer is
//! still in its write) it waits up to `gap` for the next one, `hold` and `max_len` at most in all. A
//! burst that begins with a short piece is that piece, passed on at once: a keystroke's echo is never
//! held. A short piece after full ones ends the write on macOS. Linux hands over whatever has come so
//! far, so a piece in the middle of a write can be short as well: there the burst ends once nothing
//! follows within `tail_gap`.

use std::io::{self, Read};
use std::time::{Duration, Instant};

/// A read this long or longer may be part of a longer write: macOS hands a write over in 1 KiB
/// pieces, Linux in up to 4 KiB.
pub const OUTPUT_PIECE: usize = 1024;
/// How long to wait for the next piece of a write. Pieces come microseconds apart, but on a busy
/// machine the writer can be off the CPU for milliseconds mid-write. Only a write that ends on a
/// full piece waits this long for nothing.
pub const OUTPUT_GAP: Duration = Duration::from_millis(8);
/// How long to wait for more after a short piece that follows full ones. Nothing on macOS, where it is
/// the end of the write. Elsewhere, where it may not be, the last piece of a long write waits this
/// long for nothing.
pub const OUTPUT_TAIL_GAP: Duration = if cfg!(target_os = "macos") { Duration::ZERO } else { Duration::from_millis(2) };
/// The longest a burst is held in all: a program that writes without pause is passed on at least
/// this often (30 times a second). On a machine with every core busy a 28 KB redraw took more than
/// 16 ms to come through.
pub const OUTPUT_HOLD: Duration = Duration::from_millis(33);
/// The most a burst holds.
pub const OUTPUT_BATCH_MAX: usize = 1 << 20;

/// The most one read takes.
const READ_LEN: usize = 64 * 1024;

/// Reads a terminal's output a burst at a time (see the module notes). Without a descriptor to wait
/// on (Windows), each read is a burst of its own.
pub struct BurstReader<R> {
    reader: R,
    #[cfg(unix)]
    poll_fd: Option<std::os::fd::OwnedFd>,
    buf: Vec<u8>,
    pub piece: usize,
    pub gap: Duration,
    pub tail_gap: Duration,
    pub hold: Duration,
    pub max_len: usize,
}

impl<R: Read> BurstReader<R> {
    /// `poll_fd`: a descriptor that is readable when `reader` is (the PTY master); it is duplicated,
    /// so it stays valid as long as the reader, whoever closes the original.
    pub fn new(reader: R, poll_fd: Option<i32>) -> Self {
        #[cfg(unix)]
        let poll_fd = poll_fd.and_then(|fd| {
            use std::os::fd::{BorrowedFd, OwnedFd};
            if fd < 0 {
                return None;
            }
            // SAFETY: the caller's descriptor is open for this call; the clone is ours.
            unsafe { BorrowedFd::borrow_raw(fd) }
                .try_clone_to_owned()
                .ok()
                .map(OwnedFd::from)
        });
        #[cfg(not(unix))]
        let _ = poll_fd;
        Self {
            reader,
            #[cfg(unix)]
            poll_fd,
            buf: vec![0; READ_LEN],
            piece: OUTPUT_PIECE,
            gap: OUTPUT_GAP,
            tail_gap: OUTPUT_TAIL_GAP,
            hold: OUTPUT_HOLD,
            max_len: OUTPUT_BATCH_MAX,
        }
    }

    /// The next burst; empty at the end of the output. Blocks until the first piece comes.
    pub fn read_burst(&mut self) -> io::Result<&[u8]> {
        // The room a long burst took is given back (a flood takes it again every `hold`).
        if self.buf.len() > READ_LEN {
            self.buf = vec![0; READ_LEN];
        }
        let mut len = loop {
            match self.reader.read(&mut self.buf) {
                Ok(n) => break n,
                Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
                Err(err) => return Err(err),
            }
        };
        let until = Instant::now() + self.hold;
        let mut last = len;
        while len < self.max_len {
            let gap = if last >= self.piece {
                self.gap
            } else if len > last {
                self.tail_gap
            } else {
                Duration::ZERO
            };
            let now = Instant::now();
            if gap.is_zero() || now >= until || !self.readable_within((until - now).min(gap)) {
                break;
            }
            if self.buf.len() - len < READ_LEN / 4 {
                self.buf.resize(self.buf.len() * 2, 0);
            }
            last = match self.reader.read(&mut self.buf[len..]) {
                Ok(n) => n,
                Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
                // The end (or an error) comes with the next read, after what was read is passed on.
                Err(_) => 0,
            };
            if last == 0 {
                break;
            }
            len += last;
        }
        Ok(&self.buf[..len])
    }

    #[cfg(unix)]
    fn readable_within(&self, timeout: Duration) -> bool {
        use std::os::fd::AsRawFd;
        let Some(fd) = self.poll_fd.as_ref() else { return false };
        let mut pfd = libc::pollfd { fd: fd.as_raw_fd(), events: libc::POLLIN, revents: 0 };
        // poll(2) counts whole milliseconds: round up so a short wait is not no wait.
        let ms = timeout.as_micros().div_ceil(1000).min(i32::MAX as u128) as i32;
        loop {
            // SAFETY: one valid pollfd for the duration of the call.
            let ready = unsafe { libc::poll(&mut pfd, 1, ms) };
            if ready < 0 && io::Error::last_os_error().kind() == io::ErrorKind::Interrupted {
                continue;
            }
            // Readable, or hung up / errored: the read says which.
            return ready > 0 && pfd.revents & (libc::POLLIN | libc::POLLHUP | libc::POLLERR) != 0;
        }
    }

    #[cfg(not(unix))]
    fn readable_within(&self, _timeout: Duration) -> bool {
        false
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::io::Write;
    use std::os::fd::AsRawFd;
    use std::os::unix::net::UnixStream;
    use std::thread;

    fn pair() -> (UnixStream, BurstReader<UnixStream>) {
        let (writer, reader) = UnixStream::pair().unwrap();
        let fd = reader.as_raw_fd();
        let mut burst = BurstReader::new(reader, Some(fd));
        // Pieces as a macOS PTY hands them over (a socket hands over all there is).
        burst.piece = 1024;
        (writer, burst)
    }

    /// Reads at most `piece` bytes at a time, as a PTY does.
    struct Pieces(UnixStream, usize);
    impl Read for Pieces {
        fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
            let n = buf.len().min(self.1);
            self.0.read(&mut buf[..n])
        }
    }

    #[test]
    fn a_write_handed_over_in_pieces_is_one_burst() {
        let (mut writer, reader) = UnixStream::pair().unwrap();
        let fd = reader.as_raw_fd();
        let mut burst = BurstReader::new(Pieces(reader, 1024), Some(fd));
        burst.gap = Duration::from_millis(200);
        burst.hold = Duration::from_secs(5);
        let frame: Vec<u8> = (0..25_000u32).map(|i| b'a' + (i % 26) as u8).collect();
        let sent = frame.clone();
        let feeder = thread::spawn(move || {
            // 24 full pieces and a short one, each a little after the one before.
            for piece in sent.chunks(1024) {
                writer.write_all(piece).unwrap();
                thread::sleep(Duration::from_millis(2));
            }
            thread::sleep(Duration::from_millis(600));
            writer.write_all(b"next").unwrap();
            writer
        });
        assert_eq!(burst.read_burst().unwrap(), &frame[..]);
        assert_eq!(burst.read_burst().unwrap(), b"next");
        drop(feeder.join().unwrap());
        assert!(burst.read_burst().unwrap().is_empty(), "the end of the output");
    }

    /// Linux: a piece in the middle of a write can be a short one, even of a single byte.
    #[test]
    fn a_short_piece_after_full_ones_may_be_followed_by_the_rest_of_the_write() {
        let frame: Vec<u8> = (0..9_001u32).map(|i| b'a' + (i % 26) as u8).collect();
        let feed = |tail_gap: u64| {
            let (mut writer, mut burst) = pair();
            burst.gap = Duration::from_secs(1);
            burst.tail_gap = Duration::from_millis(tail_gap);
            burst.hold = Duration::from_secs(10);
            let sent = frame.clone();
            let feeder = thread::spawn(move || {
                let (start, rest) = sent.split_at(4_096);
                let (short, rest) = rest.split_at(1);
                for piece in [start, short, rest] {
                    writer.write_all(piece).unwrap();
                    thread::sleep(Duration::from_millis(100));
                }
                thread::sleep(Duration::from_millis(2_000));
                writer.write_all(b"next").unwrap();
            });
            let mut bursts = Vec::new();
            loop {
                match burst.read_burst().unwrap() {
                    [] => break,
                    data => bursts.push(data.len()),
                }
            }
            feeder.join().unwrap();
            bursts
        };
        assert_eq!(feed(1_000), [9_001, 4]);
        // macOS: a short piece is the end of a write.
        assert_eq!(feed(0), [4_097, 4_904, 4]);
    }

    /// A real terminal: a program's one 250 KB write (handed over in 1 KiB pieces on macOS, in pieces
    /// of any length on Linux) is one burst, its prompt after a pause another.
    #[test]
    fn a_programs_single_write_through_a_terminal_is_one_burst() {
        if !std::path::Path::new("/usr/bin/perl").exists() {
            return;
        }
        let script = r#"$| = 1; syswrite(STDOUT, "x" x 250000); select(undef, undef, undef, 3); syswrite(STDOUT, "DONE");"#;
        let handle = crate::PtyHandle::spawn(crate::SpawnRequest {
            shell: None,
            command: Some(vec!["/usr/bin/perl".into(), "-e".into(), script.into()]),
            cwd: std::env::temp_dir(),
            cols: 80,
            rows: 24,
            cell_width: 9,
            cell_height: 20,
            env: Default::default(),
            shell_integration_dir: None,
        })
        .unwrap();
        let mut burst = BurstReader::new(handle.reader, handle.master.as_raw_fd());
        // Shorter than the program's pause, and long enough for a writer that a busy machine keeps
        // off the CPU in the middle of its write.
        burst.gap = Duration::from_secs(1);
        if !burst.tail_gap.is_zero() {
            burst.tail_gap = burst.gap;
        }
        burst.hold = Duration::from_secs(10);
        let mut bursts = Vec::new();
        loop {
            match burst.read_burst() {
                Ok([]) | Err(_) => break,
                Ok(data) => bursts.push(data.to_vec()),
            }
            if bursts.last().is_some_and(|b| b.ends_with(b"DONE")) {
                break;
            }
        }
        let mut child = handle.child;
        let _ = child.wait();
        let sizes: Vec<usize> = bursts.iter().map(Vec::len).collect();
        assert_eq!(sizes, vec![250_000, 4], "bursts: {sizes:?}");
    }

    #[test]
    fn a_short_piece_is_passed_on_at_once() {
        let (mut writer, mut burst) = pair();
        // A wait for more would be long enough to see.
        burst.gap = Duration::from_secs(2);
        burst.tail_gap = Duration::from_secs(2);
        burst.hold = Duration::from_secs(2);
        writer.write_all(b"x").unwrap();
        let started = Instant::now();
        assert_eq!(burst.read_burst().unwrap(), b"x");
        assert!(started.elapsed() < Duration::from_secs(1), "an echo waited {:?}", started.elapsed());
    }

    #[test]
    fn a_full_piece_with_nothing_after_it_waits_one_gap() {
        let (mut writer, mut burst) = pair();
        burst.gap = Duration::from_millis(50);
        burst.hold = Duration::from_secs(1);
        writer.write_all(&[b'y'; 1024]).unwrap();
        let started = Instant::now();
        assert_eq!(burst.read_burst().unwrap().len(), 1024);
        let waited = started.elapsed();
        assert!(waited >= Duration::from_millis(45) && waited < Duration::from_secs(1), "waited {waited:?}");
    }

    #[test]
    fn endless_output_is_passed_on_at_least_every_hold() {
        let (writer, reader) = UnixStream::pair().unwrap();
        let fd = reader.as_raw_fd();
        let mut burst = BurstReader::new(Pieces(reader, 1024), Some(fd));
        // Longer than a busy machine keeps the feeder off the CPU.
        burst.gap = Duration::from_millis(200);
        burst.hold = Duration::from_millis(200);
        let stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let stopping = stop.clone();
        let feeder = thread::spawn(move || {
            let mut writer = writer;
            while !stopping.load(std::sync::atomic::Ordering::Relaxed) {
                if writer.write_all(&[b'z'; 1024]).is_err() {
                    break;
                }
                thread::sleep(Duration::from_millis(1));
            }
        });
        let started = Instant::now();
        let first = burst.read_burst().unwrap().len();
        let took = started.elapsed();
        stop.store(true, std::sync::atomic::Ordering::Relaxed);
        drop(burst);
        feeder.join().unwrap();
        assert!(first > 1024, "pieces were gathered: {first}");
        assert!(took < Duration::from_secs(1), "held {took:?}");
    }

    #[test]
    fn a_burst_stops_at_its_size_limit() {
        let (mut writer, reader) = UnixStream::pair().unwrap();
        let fd = reader.as_raw_fd();
        let mut burst = BurstReader::new(Pieces(reader, 1024), Some(fd));
        burst.max_len = 8 * 1024;
        burst.gap = Duration::from_millis(200);
        burst.hold = Duration::from_secs(5);
        let feeder = thread::spawn(move || {
            for _ in 0..32 {
                writer.write_all(&[b'w'; 1024]).unwrap();
            }
            writer
        });
        let first = burst.read_burst().unwrap().len();
        assert_eq!(first, 8 * 1024);
        let mut rest = 0;
        while first + rest < 32 * 1024 {
            rest += burst.read_burst().unwrap().len();
        }
        drop(feeder.join().unwrap());
    }
}
