//! Per-terminal exit notifications, polled alongside the terminal's I/O.
use super::protocol;
use std::io::{self, Read};
use std::os::fd::{AsRawFd, FromRawFd, RawFd};
use std::time::Duration;

fn status_pipe() -> io::Result<(std::fs::File, std::fs::File)> {
    let mut fds = [0; 2];
    if unsafe { libc::pipe(fds.as_mut_ptr()) } != 0 {
        return Err(io::Error::last_os_error());
    }
    protocol::set_cloexec(fds[0]);
    protocol::set_cloexec(fds[1]);
    // SAFETY: both ends were just created and are owned here.
    Ok(unsafe { (std::fs::File::from_raw_fd(fds[0]), std::fs::File::from_raw_fd(fds[1])) })
}

fn write_status(tx: &std::fs::File, status: i32) {
    let bytes = status.to_ne_bytes();
    unsafe { libc::write(tx.as_raw_fd(), bytes.as_ptr().cast(), 4) };
}

/// On macOS a kqueue is itself pollable alongside the master and the sockets.
/// One terminal worker can therefore drain output and reap its child without a
/// second thread or a status pipe. Other systems keep the portable waiters.
pub enum ExitWatch {
    #[cfg(target_os = "macos")]
    Process {
        queue: std::fs::File,
        child: Option<i32>,
    },
    Pipe(std::fs::File),
}

impl ExitWatch {
    pub fn new(pid: i32, adopted: bool) -> io::Result<Self> {
        #[cfg(target_os = "macos")]
        {
            let fd = unsafe { libc::kqueue() };
            if fd >= 0 {
                // SAFETY: kqueue just created the descriptor.
                let queue = unsafe { std::fs::File::from_raw_fd(fd) };
                protocol::set_cloexec(fd);
                let change = libc::kevent {
                    ident: pid as _,
                    filter: libc::EVFILT_PROC,
                    flags: libc::EV_ADD | libc::EV_ONESHOT,
                    fflags: libc::NOTE_EXIT,
                    data: 0,
                    udata: std::ptr::null_mut(),
                };
                if unsafe { libc::kevent(fd, &change, 1, std::ptr::null_mut(), 0, std::ptr::null()) } == 0 {
                    return Ok(Self::Process { queue, child: (!adopted).then_some(pid) });
                }
                // A very short command may have exited already. waitpid still has its code.
            }
        }
        if adopted { watch_non_child(pid) } else { start_waiter(pid) }.map(Self::Pipe)
    }

    pub fn fd(&self) -> RawFd {
        match self {
            #[cfg(target_os = "macos")]
            Self::Process { queue, .. } => queue.as_raw_fd(),
            Self::Pipe(pipe) => pipe.as_raw_fd(),
        }
    }

    pub fn status(&mut self) -> Option<i32> {
        match self {
            #[cfg(target_os = "macos")]
            Self::Process { child, .. } => {
                let Some(pid) = *child else { return Some(protocol::UNKNOWN_STATUS) };
                let mut status = 0;
                let rc = unsafe { libc::waitpid(pid, &mut status, libc::WNOHANG) };
                if rc == 0 || (rc < 0 && io::Error::last_os_error().kind() == io::ErrorKind::Interrupted) {
                    return None;
                }
                *child = None;
                Some(if rc == pid { status } else { protocol::UNKNOWN_STATUS })
            }
            Self::Pipe(pipe) => {
                let mut bytes = [0; 4];
                pipe.read_exact(&mut bytes).ok().map(|_| i32::from_ne_bytes(bytes))
            }
        }
    }
}

#[cfg(target_os = "macos")]
impl Drop for ExitWatch {
    fn drop(&mut self) {
        // After one terminal hands over, its former host may still own siblings.
        // Only that host can reap the original child until it too exits.
        if let Self::Process { child: Some(pid), .. } = self {
            super::watch_child(*pid);
        }
    }
}

/// A thread that waits for a program this process did not start (a successor's) and writes
/// [`protocol::UNKNOWN_STATUS`] to the returned pipe when it is gone: kqueue `NOTE_EXIT` on BSD,
/// a pidfd on Linux, else `kill(pid, 0)` twice a second.
fn watch_non_child(pid: i32) -> io::Result<std::fs::File> {
    let (rx, tx) = status_pipe()?;
    #[cfg(any(target_os = "ios", target_os = "freebsd"))]
    {
        let kq = unsafe { libc::kqueue() };
        if kq >= 0 {
            let change = libc::kevent {
                ident: pid as libc::uintptr_t,
                filter: libc::EVFILT_PROC,
                flags: libc::EV_ADD | libc::EV_ONESHOT,
                fflags: libc::NOTE_EXIT,
                data: 0,
                udata: std::ptr::null_mut(),
            };
            let rc = unsafe { libc::kevent(kq, &change, 1, std::ptr::null_mut(), 0, std::ptr::null()) };
            if rc < 0 {
                // ESRCH: gone already.
                unsafe { libc::close(kq) };
                write_status(&tx, protocol::UNKNOWN_STATUS);
                return Ok(rx);
            }
            std::thread::Builder::new().name("pty-holder-watch".into()).stack_size(64 * 1024).spawn(move || {
                loop {
                    let mut event: libc::kevent = unsafe { std::mem::zeroed() };
                    let n = unsafe { libc::kevent(kq, std::ptr::null(), 0, &mut event, 1, std::ptr::null()) };
                    if n > 0 || (n < 0 && io::Error::last_os_error().kind() != io::ErrorKind::Interrupted) {
                        break;
                    }
                }
                unsafe { libc::close(kq) };
                write_status(&tx, protocol::UNKNOWN_STATUS);
            })?;
            return Ok(rx);
        }
    }
    #[cfg(any(target_os = "linux", target_os = "android"))]
    {
        let fd = unsafe { libc::syscall(libc::SYS_pidfd_open, pid, 0) } as i32;
        if fd >= 0 {
            std::thread::Builder::new().name("pty-holder-watch".into()).stack_size(64 * 1024).spawn(move || {
                let mut p = libc::pollfd { fd, events: libc::POLLIN, revents: 0 };
                while unsafe { libc::poll(&mut p, 1, -1) } < 0
                    && io::Error::last_os_error().kind() == io::ErrorKind::Interrupted
                {}
                unsafe { libc::close(fd) };
                write_status(&tx, protocol::UNKNOWN_STATUS);
            })?;
            return Ok(rx);
        }
        if io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH) {
            write_status(&tx, protocol::UNKNOWN_STATUS);
            return Ok(rx);
        }
    }
    std::thread::Builder::new().name("pty-holder-watch".into()).stack_size(64 * 1024).spawn(move || {
        while unsafe { libc::kill(pid, 0) } == 0 || io::Error::last_os_error().raw_os_error() != Some(libc::ESRCH) {
            std::thread::sleep(Duration::from_millis(500));
        }
        write_status(&tx, protocol::UNKNOWN_STATUS);
    })?;
    Ok(rx)
}

/// A thread that waits for the program and writes its `waitpid` status to the returned pipe.
fn start_waiter(pid: i32) -> io::Result<std::fs::File> {
    let (rx, tx) = status_pipe()?;
    std::thread::Builder::new().name("pty-holder-wait".into()).stack_size(64 * 1024).spawn(move || {
        let mut status: libc::c_int = 0;
        loop {
            let r = unsafe { libc::waitpid(pid, &mut status, 0) };
            if r == pid {
                break;
            }
            if r < 0 && io::Error::last_os_error().kind() != io::ErrorKind::Interrupted {
                status = 1 << 8;
                break;
            }
        }
        write_status(&tx, status);
    })?;
    Ok(rx)
}
