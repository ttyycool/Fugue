//! In an installed Mac app the server executable also owns the status item.
//! Load AppKit only for a GUI launch. The standalone binary, CLI, host, probes
//! and headless regression instances must work without Swift or a window server.
//!
//! A server with a status item cannot go on in the process of the server before it. The menu bar
//! (ControlCenter) knows an item's process by pid and exec generation: after an exec in place it
//! refuses the new image's item as the exiting process's, and AppKit connects again ten times a
//! second for as long as the server lives. On 2026-12-22 a race in that loop aborted a server
//! four and a half hours after its restart. So an image that finds itself in a running server's
//! process starts the server as a new process instead, before it loads AppKit (`start_anew`).

use std::ffi::CString;
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

type RunMenu = unsafe extern "C" fn(i32);

/// "1" for the image a restart in place execs (`relaunch` in `main.rs`), "0" for the new process
/// that image starts.
pub const RELAUNCHED: &str = "FUGUE_SERVER_RELAUNCHED";

/// Where nothing says so, a process older than this did not just start: an earlier server ran in
/// it. The first restart onto this build shows only so, since servers from before `RELAUNCHED`
/// make it. Generous, because macOS can check a new binary for seconds before its `main` runs.
const JUST_STARTED: Duration = Duration::from_secs(60);

fn library(exe: &Path) -> Option<PathBuf> {
    let dir = exe.parent()?;
    let contents = dir.parent()?;
    if exe.file_name()? != "Fugue Server" || dir.file_name()? != "MacOS"
        || contents.file_name()? != "Contents" || contents.parent()?.file_name()? != "Fugue Server.app" {
        return None;
    }
    Some(contents.join("Frameworks/libFugueServerMenu.dylib"))
}

fn menu_only(args: &[String]) -> bool {
    args.iter().any(|a| matches!(a.as_str(), "--show-settings" | "--request-permission" | "--after-update"))
}

fn load(path: &Path) -> anyhow::Result<RunMenu> {
    let name = CString::new(path.as_os_str().as_bytes())?;
    // SAFETY: the absolute path points inside our signed bundle. Keep the
    // library loaded for the lifetime of AppKit and all Swift callbacks.
    unsafe {
        let handle = libc::dlopen(name.as_ptr(), libc::RTLD_NOW | libc::RTLD_LOCAL);
        anyhow::ensure!(!handle.is_null(), "could not load {}", path.display());
        let entry = libc::dlsym(handle, c"fugue_server_menu_run".as_ptr());
        anyhow::ensure!(!entry.is_null(), "no menu entry in {}", path.display());
        Ok(std::mem::transmute::<*mut libc::c_void, RunMenu>(entry))
    }
}

/// Whether an earlier server ran in this process: a restart in place put this image there.
fn took_over(relaunched: Option<&str>, age: Duration) -> bool {
    relaunched.map_or(age > JUST_STARTED, |said| said == "1")
}

/// How long ago this process started; an exec does not change that.
fn process_age() -> Duration {
    // SAFETY: the kernel fills at most `size` bytes of a plain C struct, and says how many.
    let started = unsafe {
        let mut info: libc::proc_bsdinfo = std::mem::zeroed();
        let size = std::mem::size_of_val(&info) as libc::c_int;
        let into = std::ptr::from_mut(&mut info).cast();
        if libc::proc_pidinfo(libc::getpid(), libc::PROC_PIDTBSDINFO, 0, into, size) != size {
            return Duration::ZERO;
        }
        UNIX_EPOCH + Duration::from_secs(info.pbi_start_tvsec) + Duration::from_micros(info.pbi_start_tvusec)
    };
    SystemTime::now().duration_since(started).unwrap_or_default()
}

/// Starts `exe args…` as a new process with this one's output and environment, and otherwise as
/// the apps start the server (`FugueServerSpawner.swift`): in a session of its own, and its own
/// responsible process, so its terminals' privacy permissions stay "Fugue Server"'s. Its pid.
fn start_anew(exe: &Path, args: &[String]) -> std::io::Result<libc::pid_t> {
    const POSIX_SPAWN_SETSID: libc::c_short = 0x0400;
    type SetDisclaim = unsafe extern "C" fn(*mut libc::posix_spawnattr_t, libc::c_int) -> libc::c_int;
    let checked = |rc: libc::c_int| if rc == 0 { Ok(()) } else { Err(std::io::Error::from_raw_os_error(rc)) };
    let exe = CString::new(exe.as_os_str().as_bytes())?;
    let args = args.iter().map(|a| CString::new(a.as_bytes())).collect::<Result<Vec<_>, _>>()?;
    let mut argv: Vec<*mut libc::c_char> = std::iter::once(&exe).chain(&args).map(|a| a.as_ptr().cast_mut()).collect();
    argv.push(std::ptr::null_mut());
    // SAFETY: every pointer outlives the call. The private symbol is looked up at run time;
    // without it the new process keeps this one's responsibility, as with the apps' spawner.
    unsafe {
        let mut attributes: libc::posix_spawnattr_t = std::mem::zeroed();
        checked(libc::posix_spawnattr_init(&mut attributes))?;
        libc::posix_spawnattr_setflags(&mut attributes, POSIX_SPAWN_SETSID);
        let symbol = libc::dlsym(libc::RTLD_DEFAULT, c"responsibility_spawnattrs_setdisclaim".as_ptr());
        if !symbol.is_null() {
            std::mem::transmute::<*mut libc::c_void, SetDisclaim>(symbol)(&mut attributes, 1);
        }
        let mut pid = 0;
        let spawned = checked(libc::posix_spawn(
            &mut pid, exe.as_ptr(), std::ptr::null(), &attributes, argv.as_ptr(), *libc::_NSGetEnviron()));
        libc::posix_spawnattr_destroy(&mut attributes);
        spawned.map(|()| pid)
    }
}

pub fn run() -> anyhow::Result<bool> {
    // Taken out while this is the only thread, so no terminal inherits it.
    let relaunched = std::env::var(RELAUNCHED).ok();
    std::env::remove_var(RELAUNCHED);
    let exe = std::env::current_exe()?;
    let resolved = std::fs::canonicalize(&exe).unwrap_or_else(|_| exe.clone());
    let Some(path) = library(&resolved) else { return Ok(false) };
    let args: Vec<String> = std::env::args().skip(1).collect();
    if exe.file_name() != resolved.file_name() {
        // Older clients use the public symlink. AppKit needs the bundle entry.
        use std::os::unix::process::CommandExt;
        return Err(std::process::Command::new(&resolved).args(&args).exec().into());
    }
    let only = menu_only(&args);
    if !only && (std::env::var("FUGUE_NO_MENU_BAR_HELPER").as_deref() == Ok("1")
        || args.iter().any(|a| matches!(a.as_str(), "--daemon" | "-V" | "--version" | "--help" | "-h"))
        || (args.iter().any(|a| a == "--http-bind") && !args.iter().any(|a| a == "--control-socket"))) {
        return Ok(false);
    }
    if !only && took_over(relaunched.as_deref(), process_age()) {
        std::env::set_var(RELAUNCHED, "0");
        match start_anew(&resolved, &args) {
            Ok(pid) => {
                eprintln!("Fugue Server: restarted as a new process, {pid}, for its menu bar icon");
                return Ok(true);
            }
            // Its terminals wait for a server: better one without its icon than none.
            Err(err) => eprintln!("Fugue Server: could not restart as a new process, going on in this one: {err}"),
        }
        std::env::remove_var(RELAUNCHED);
    }
    let entry = load(&path)?;
    if !only {
        // Wait until the instance lock is ours. A second launcher must never
        // put up a second menu for the same server.
        let (tx, rx) = std::sync::mpsc::channel();
        let worker = std::thread::Builder::new().name("fugue-server".into()).spawn(move || {
            let status = match super::run_server(Some(tx)) {
                Ok(()) => 0,
                Err(err) => {
                    eprintln!("Fugue Server: {err:#}");
                    1
                }
            };
            std::process::exit(status);
        })?;
        if rx.recv().is_err() {
            // Let the worker report its startup error and exit status.
            worker.join().map_err(|_| anyhow::anyhow!("server startup panicked"))?;
            return Ok(true);
        }
    }
    // SAFETY: the library exports this C ABI, and main owns the AppKit thread.
    unsafe { entry(i32::from(!only)) };
    Ok(true)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_the_bundled_main_executable_loads_the_menu() {
        let dir = Path::new("/Applications/Fugue.app/Contents/Helpers/Fugue Server.app/Contents/MacOS");
        assert_eq!(
            library(&dir.join("Fugue Server")),
            Some(dir.parent().unwrap().join("Frameworks/libFugueServerMenu.dylib"))
        );
        assert!(library(&dir.join("Fugue Host")).is_none());
        assert!(library(Path::new("/usr/local/bin/fugue-server")).is_none());
        assert!(!menu_only(&[]));
        assert!(!menu_only(&["--socket".into(), "/tmp/control.sock".into()]));
        for arg in ["--after-update", "--request-permission", "--show-settings"] {
            assert!(menu_only(&[arg.into()]));
        }
    }

    #[test]
    fn an_image_in_an_earlier_servers_process_is_told_from_a_fresh_start() {
        assert!(!took_over(None, Duration::ZERO));
        // macOS checked a new binary for some seconds before it ran.
        assert!(!took_over(None, Duration::from_secs(20)));
        // A restart in place says so, however young the server was.
        assert!(took_over(Some("1"), Duration::from_secs(2)));
        // One made by a server from before `RELAUNCHED` shows by the process's age.
        assert!(took_over(None, Duration::from_secs(61)));
        // The process started for it never starts another, however slow the machine.
        assert!(!took_over(Some("0"), Duration::from_secs(61)));

        let before = process_age();
        std::thread::sleep(Duration::from_millis(20));
        let slept = process_age() - before;
        assert!(slept >= Duration::from_millis(20) && slept < Duration::from_secs(10), "{slept:?}");
    }
}
