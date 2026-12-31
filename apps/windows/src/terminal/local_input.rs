//! ConPTY writes can block while a child is busy. Neither the UI thread nor
//! the VT parser (which answers terminal queries) may wait on the pipe.
use std::io::{self, Write};
use std::sync::{Arc, Condvar, Mutex};

pub(super) const MAX_INPUT: usize = 4 * 1024 * 1024;

#[derive(Default)]
struct Pending {
    bytes: Vec<u8>,
    in_flight: usize,
    closed: bool,
}

#[derive(Default)]
struct Queue {
    pending: Mutex<Pending>,
    ready: Condvar,
}

pub(super) struct LocalInput(Arc<Queue>);

impl LocalInput {
    pub(super) fn start(mut writer: Box<dyn Write + Send>) -> io::Result<Arc<Self>> {
        let queue = Arc::new(Queue::default());
        let input = Arc::new(Self(queue.clone()));
        std::thread::Builder::new()
            .name("fugue-pty-write".into())
            .spawn(move || {
                if let Err(error) = queue.drain(&mut *writer) {
                    queue.close();
                    tracing::warn!("Local PTY write failed: {error}");
                }
            })?;
        Ok(input)
    }

    pub(super) fn is_open(&self) -> bool {
        !self.0.pending.lock().unwrap().closed
    }

    pub(super) fn send(&self, bytes: &[u8]) -> bool {
        let mut pending = self.0.pending.lock().unwrap();
        if pending.closed
            || bytes.is_empty()
            || bytes.len() > MAX_INPUT - pending.in_flight - pending.bytes.len()
        {
            return false;
        }
        pending.bytes.extend_from_slice(bytes);
        self.0.ready.notify_one();
        true
    }
}

// Only the backend owns the sender. Parser callbacks hold a Weak reference
// so a detached pane can retain its screen without keeping a writer alive.
impl Drop for LocalInput {
    fn drop(&mut self) {
        self.0.close();
    }
}

impl Queue {
    fn close(&self) {
        let mut pending = self.pending.lock().unwrap();
        pending.closed = true;
        pending.bytes = Vec::new();
        self.ready.notify_one();
    }

    fn drain(&self, writer: &mut dyn Write) -> io::Result<()> {
        let mut batch = Vec::new();
        loop {
            {
                let mut pending = self.pending.lock().unwrap();
                while pending.bytes.is_empty() && !pending.closed {
                    pending = self.ready.wait(pending).unwrap();
                }
                if pending.closed {
                    return Ok(());
                }
                std::mem::swap(&mut pending.bytes, &mut batch);
                pending.in_flight = batch.len();
            }
            let mut rest = batch.as_slice();
            while !rest.is_empty() {
                let count = match writer.write(rest) {
                    Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                    Ok(0) => return Err(io::ErrorKind::WriteZero.into()),
                    result => result?,
                };
                rest = &rest[count..];
                let mut pending = self.pending.lock().unwrap();
                pending.in_flight -= count;
                if pending.closed {
                    return Ok(());
                }
            }
            writer.flush()?;
            batch.clear();
            if batch.capacity() > 64 * 1024 {
                batch = Vec::new();
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc::{self, Receiver, Sender};
    use std::time::Duration;

    const TIMEOUT: Duration = Duration::from_secs(3);

    enum Event {
        Write(usize),
        Flush,
        Stopped,
    }

    struct Pipe {
        output: Arc<Mutex<Vec<u8>>>,
        events: Sender<Event>,
        writes: Receiver<io::Result<usize>>,
    }

    impl Write for Pipe {
        fn write(&mut self, data: &[u8]) -> io::Result<usize> {
            self.events.send(Event::Write(data.len())).unwrap();
            let count = self.writes.recv_timeout(TIMEOUT).unwrap()?;
            self.output
                .lock()
                .unwrap()
                .extend_from_slice(&data[..count]);
            Ok(count)
        }
        fn flush(&mut self) -> io::Result<()> {
            self.events.send(Event::Flush).unwrap();
            Ok(())
        }
    }

    impl Drop for Pipe {
        fn drop(&mut self) {
            let _ = self.events.send(Event::Stopped);
        }
    }

    struct Probe {
        output: Arc<Mutex<Vec<u8>>>,
        events: Receiver<Event>,
        writes: Sender<io::Result<usize>>,
    }

    impl Probe {
        fn start() -> (Arc<LocalInput>, Self) {
            let output = Arc::new(Mutex::new(Vec::new()));
            let (events, rx) = mpsc::channel();
            let (tx, writes) = mpsc::channel();
            let pipe = Pipe {
                output: output.clone(),
                events,
                writes,
            };
            (
                LocalInput::start(Box::new(pipe)).unwrap(),
                Self {
                    output,
                    events: rx,
                    writes: tx,
                },
            )
        }

        fn next(&self) -> Event {
            self.events.recv_timeout(TIMEOUT).unwrap()
        }
    }

    #[test]
    fn blocked_pipe_keeps_keys_replies_and_bracketed_paste_ordered() {
        let (sender, probe) = Probe::start();
        assert!(sender.send(b"x"));
        assert!(matches!(probe.next(), Event::Write(1)));
        let paste = "\x1b[200~中文\nok\x1b[201~";
        let reply = b"\x1b[1;3R";
        assert!(sender.send(paste.as_bytes()));
        assert!(sender.send(reply));
        assert!(sender.send(b"\r"));
        probe
            .writes
            .send(Err(io::ErrorKind::Interrupted.into()))
            .unwrap();
        assert!(matches!(probe.next(), Event::Write(1)));
        probe.writes.send(Ok(1)).unwrap();
        assert!(matches!(probe.next(), Event::Flush));
        let n = paste.len() + reply.len() + 1;
        assert!(matches!(probe.next(), Event::Write(len) if len == n));
        probe.writes.send(Ok(7)).unwrap();
        assert!(matches!(probe.next(), Event::Write(len) if len == n-7));
        probe.writes.send(Ok(n - 7)).unwrap();
        assert!(matches!(probe.next(), Event::Flush));
        assert_eq!(
            *probe.output.lock().unwrap(),
            format!("x{paste}\x1b[1;3R\r").as_bytes()
        );
        drop(sender);
        assert!(matches!(probe.next(), Event::Stopped));
    }

    #[test]
    fn budget_counts_unwritten_bytes_and_rejects_a_whole_message() {
        let (sender, probe) = Probe::start();
        assert!(!sender.send(b""));
        assert!(sender.send(&vec![b'x'; MAX_INPUT]));
        assert!(matches!(probe.next(), Event::Write(MAX_INPUT)));
        assert!(!sender.send(b"x"));
        probe.writes.send(Ok(3)).unwrap();
        assert!(matches!(probe.next(), Event::Write(n) if n == MAX_INPUT-3));
        assert!(!sender.send("中文".as_bytes()));
        assert!(sender.send("界".as_bytes()));
        drop(sender);
        probe.writes.send(Ok(1)).unwrap();
        assert!(matches!(probe.next(), Event::Stopped));
        assert_eq!(probe.output.lock().unwrap().len(), 4);
    }

    #[test]
    fn broken_or_zero_write_stops_accepting_input() {
        for result in [Ok(0), Err(io::ErrorKind::BrokenPipe.into())] {
            let (sender, probe) = Probe::start();
            assert!(sender.send(b"1"));
            assert!(matches!(probe.next(), Event::Write(1)));
            assert!(sender.send(b"2"));
            probe.writes.send(result).unwrap();
            assert!(matches!(probe.next(), Event::Stopped));
            assert!(!sender.is_open());
            assert!(!sender.send(b"3"));
        }
    }
}
