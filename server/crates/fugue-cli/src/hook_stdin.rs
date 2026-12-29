//! What an agent pipes into a hook command, read without ever blocking the agent: nothing from a
//! terminal, at most a bounded number of bytes, and only for a bounded time (the Swift CLI's
//! `readBoundedStdinIfPiped`, in its two forms).

use std::time::{Duration, Instant};

/// Reads piped stdin until it ends, `max_bytes` are read, or `total_timeout` passes
/// (`__internal ask-hook`, `__internal statusline`).
pub fn read_bounded(max_bytes: usize, total_timeout: Duration) -> Vec<u8> {
    let deadline = Instant::now() + total_timeout.max(Duration::from_millis(1));
    let mut result = Vec::new();
    read_loop(&mut result, max_bytes, usize::MAX, false, || {
        let left = deadline.saturating_duration_since(Instant::now());
        // Rounded up, as the Swift reader does: a last fraction of a millisecond still polls.
        let ms = left.as_micros().div_ceil(1000);
        (ms > 0).then_some(ms.min(i32::MAX as u128) as i32)
    });
    result
}

/// Reads what is already waiting on piped stdin: each wait is at most `per_wait`, and bytes past
/// `max_bytes` are read and dropped (`__internal session-start`).
pub fn read_waiting(max_bytes: usize, per_wait: Duration) -> Vec<u8> {
    let ms = per_wait.as_millis().min(i32::MAX as u128) as i32;
    let mut result = Vec::new();
    read_loop(&mut result, max_bytes, 256, true, || Some(ms));
    result
}

#[cfg(unix)]
fn read_loop(
    result: &mut Vec<u8>,
    max_bytes: usize,
    max_reads: usize,
    drain_past_limit: bool,
    mut next_wait_ms: impl FnMut() -> Option<i32>,
) {
    if unsafe { libc::isatty(libc::STDIN_FILENO) } != 0 {
        return;
    }
    let mut buffer = [0u8; 8192];
    let mut reads = 0;
    while reads < max_reads {
        let Some(wait) = next_wait_ms() else { break };
        let mut pfd = libc::pollfd { fd: libc::STDIN_FILENO, events: libc::POLLIN, revents: 0 };
        let ready = unsafe { libc::poll(&mut pfd, 1, wait) };
        if ready < 0 {
            if std::io::Error::last_os_error().kind() == std::io::ErrorKind::Interrupted {
                continue;
            }
            break;
        }
        if ready == 0 {
            break;
        }
        let count = unsafe { libc::read(libc::STDIN_FILENO, buffer.as_mut_ptr().cast(), buffer.len()) };
        if count < 0 {
            if std::io::Error::last_os_error().kind() == std::io::ErrorKind::Interrupted {
                continue;
            }
            break;
        }
        if count == 0 {
            break;
        }
        reads += 1;
        if result.len() < max_bytes {
            let take = (count as usize).min(max_bytes - result.len());
            result.extend_from_slice(&buffer[..take]);
        } else if !drain_past_limit {
            break;
        }
    }
}

/// Without `poll`: a reader thread, given up on when the time is over.
#[cfg(not(unix))]
fn read_loop(
    result: &mut Vec<u8>,
    max_bytes: usize,
    _max_reads: usize,
    _drain_past_limit: bool,
    mut next_wait_ms: impl FnMut() -> Option<i32>,
) {
    use std::io::{IsTerminal, Read};
    if std::io::stdin().is_terminal() {
        return;
    }
    let (tx, rx) = std::sync::mpsc::channel::<Vec<u8>>();
    std::thread::spawn(move || {
        let mut stdin = std::io::stdin();
        let mut buffer = [0u8; 8192];
        loop {
            match stdin.read(&mut buffer) {
                Ok(0) | Err(_) => break,
                Ok(n) => {
                    if tx.send(buffer[..n].to_vec()).is_err() {
                        break;
                    }
                }
            }
        }
    });
    while result.len() < max_bytes {
        let Some(wait) = next_wait_ms() else { break };
        match rx.recv_timeout(Duration::from_millis(wait.max(0) as u64)) {
            Ok(chunk) => {
                let take = chunk.len().min(max_bytes - result.len());
                result.extend_from_slice(&chunk[..take]);
            }
            Err(_) => break,
        }
    }
}
