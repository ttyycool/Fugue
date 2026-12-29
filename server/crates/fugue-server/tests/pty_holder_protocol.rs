//! The PTY holder on its own (`fugue-server pty-holder`, `fugue_pty::holder`), driven the way a
//! server drives it: spawn, `Welcome` with the master descriptor, output from a sequence number,
//! input and window size on the passed descriptor, exit reports, detach and re-attach, hangup,
//! version refusal, and the holder's lifetime rules.
#![cfg(unix)]

mod holder_support;

use fugue_pty::holder::protocol::{kind, Hello, MIN_VERSION, VERSION};
use fugue_pty::holder::{spawn_holder, HolderError, HolderLink, HolderReader, HolderWriter, SpawnOptions};
use fugue_pty::SpawnRequest;
use holder_support::{
    alive, configure_isolated_command, isolated_env, server_exe, stage_isolated_server, wait_gone, Scratch,
};
use std::collections::HashMap;
use std::io::Write;
use std::os::fd::AsRawFd;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

fn request(command: &[&str]) -> SpawnRequest {
    SpawnRequest {
        shell: None,
        command: Some(command.iter().map(|s| s.to_string()).collect()),
        cwd: std::env::temp_dir(),
        cols: 80,
        rows: 24,
        cell_width: 9,
        cell_height: 20,
        env: HashMap::new(),
        shell_integration_dir: None,
    }
}

fn spawn(scratch: &Scratch, block: &str, command: &[&str], orphan_timeout: Duration) -> HolderLink {
    let exe = server_exe();
    spawn_with_disclaim(
        &exe,
        scratch,
        block,
        command,
        orphan_timeout,
        fugue_pty::holder::should_disclaim_responsibility(&exe),
    )
}

fn spawn_with_disclaim(
    exe: &Path,
    scratch: &Scratch,
    block: &str,
    command: &[&str],
    orphan_timeout: Duration,
    disclaim_responsibility: bool,
) -> HolderLink {
    let dir = scratch.holders_dir();
    std::fs::create_dir_all(&dir).unwrap();
    let socket = fugue_pty::holder::socket_path(&dir, block);
    let mut req = request(command);
    req.cwd = scratch.dir.clone();
    req.env = isolated_env(&scratch.dir);
    spawn_holder(SpawnOptions {
        exe,
        socket: &socket,
        block_id: block,
        request: req,
        ring_bytes: 64 * 1024,
        orphan_timeout,
        extra: serde_json::json!({ "session_id": "session:T" }),
        log: Some(&scratch.dir.join("holders.log")),
        server_version: "test",
        disclaim_responsibility,
        cap_version: None,
        hang_up_when_orphaned: false,
        fingerprint_override: None,
    })
    .expect("holder starts")
}

/// Output frames until `pred` holds for everything read (from `from`), with the exit if one came.
struct Stream {
    reader: HolderReader,
    text: String,
    next_seq: u64,
    exit: Option<fugue_pty::holder::ExitReport>,
}

impl Stream {
    fn new(reader: HolderReader, from: u64) -> Self {
        reader.set_timeout(Some(Duration::from_secs(10)));
        Self { reader, text: String::new(), next_seq: from, exit: None }
    }

    fn until(&mut self, what: &str, pred: impl Fn(&Self) -> bool) {
        let deadline = Instant::now() + Duration::from_secs(10);
        while !pred(self) {
            assert!(Instant::now() < deadline, "timed out waiting for {what}; got {:?}", self.text);
            let msg = self.reader.next().unwrap_or_else(|e| panic!("waiting for {what}: {e}; got {:?}", self.text)).expect("holder open");
            match msg.kind {
                kind::OUTPUT => {
                    let (seq, data) = msg.as_output().unwrap();
                    assert_eq!(seq, self.next_seq, "output is contiguous");
                    self.next_seq = seq + data.len() as u64;
                    self.text.push_str(&String::from_utf8_lossy(data));
                }
                kind::EXIT => self.exit = Some(msg.parse_json().unwrap()),
                _ => {}
            }
        }
    }

    fn until_text(&mut self, needle: &str) {
        self.until(needle, |s| s.text.contains(needle));
    }
}

fn type_into(master: &std::os::fd::OwnedFd, text: &str) {
    let mut f = std::fs::File::from(master.try_clone().unwrap());
    f.write_all(text.as_bytes()).unwrap();
}

fn set_size(master: &std::os::fd::OwnedFd, cols: u16, rows: u16) {
    let ws = libc::winsize { ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0 };
    assert_eq!(unsafe { libc::ioctl(master.as_raw_fd(), libc::TIOCSWINSZ, &ws) }, 0);
}

fn open(link: HolderLink) -> (HolderWriter, Stream, std::os::fd::OwnedFd, fugue_pty::holder::Welcome) {
    let welcome = link.welcome.clone();
    let master = link.master.try_clone().unwrap();
    let (writer, reader) = link.split().unwrap();
    (writer, Stream::new(reader, 0), master, welcome)
}

#[test]
fn a_holder_runs_the_program_and_the_server_types_and_resizes_on_the_passed_master() {
    let scratch = Scratch::new("io");
    let link = spawn(&scratch, "block:IO", &["/bin/sh"], Duration::from_secs(60));
    let (writer, mut out, master, welcome) = open(link);
    assert_eq!(welcome.version, VERSION);
    assert!(alive(welcome.holder_pid) && alive(welcome.child_pid));
    assert_eq!(welcome.block_id, "block:IO");
    // Its metadata names it and the program.
    let meta: fugue_pty::holder::HolderMeta = serde_json::from_slice(
        &std::fs::read(scratch.holders_dir().join("IO.json")).unwrap(),
    )
    .unwrap();
    assert_eq!((meta.holder_pid, meta.child_pid), (welcome.holder_pid, welcome.child_pid));
    assert_eq!(meta.extra["session_id"], "session:T");
    assert_eq!(meta.command, Some(vec!["/bin/sh".to_string()]));
    // Both name the holder code it runs.
    assert_eq!(welcome.holder_fingerprint.as_deref(), Some(fugue_pty::holder::FINGERPRINT));
    assert_eq!(meta.fingerprint.as_deref(), Some(fugue_pty::holder::FINGERPRINT));

    writer.resume(0).unwrap();
    type_into(&master, "echo hel''lo\n");
    // At the prompt again: macOS's sh can undo a size set while it finishes a command (also with
    // a terminal started directly, without a holder).
    out.until("the prompt after hello", |s| s.text.split("hello").nth(1).is_some_and(|rest| rest.contains("$ ")));
    // The window size set on the passed descriptor reaches the program.
    set_size(&master, 101, 33);
    type_into(&master, "stty size\n");
    out.until_text("33 101");
    // The foreground group and the terminal's mode read on it too.
    // (`stty` prints before the shell takes the terminal back.)
    let deadline = Instant::now() + Duration::from_secs(5);
    let mut group = unsafe { libc::tcgetpgrp(master.as_raw_fd()) };
    while group != welcome.child_pid && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(20));
        group = unsafe { libc::tcgetpgrp(master.as_raw_fd()) };
    }
    assert_eq!(group, welcome.child_pid, "the shell is in front");
    // (Its line editor reads raw input; what matters here is that the mode can be read at all.)
    assert!(fugue_pty::foreground_reads_raw_input(Some(master.as_raw_fd()), group).is_some());

    type_into(&master, "exit 3\n");
    out.until("the exit", |s| s.exit.is_some());
    assert_eq!(out.exit.as_ref().unwrap().code, 3);
    writer.exit_ack().unwrap();
    drop(master);
    assert!(wait_gone(welcome.holder_pid, Duration::from_secs(5)), "the holder exits once its exit is taken");
    assert!(!scratch.holders_dir().join("IO.sock").exists() && !scratch.holders_dir().join("IO.json").exists());
    scratch.assert_no_holders(Duration::from_secs(2));
}

#[test]
fn a_detached_holder_keeps_the_program_and_its_output_for_the_next_server() {
    let scratch = Scratch::new("re");
    let link = spawn(&scratch, "block:RE", &["/bin/sh"], Duration::from_secs(60));
    let (writer, mut out, master, welcome) = open(link);
    writer.resume(0).unwrap();
    type_into(&master, "echo o''ne\n");
    out.until_text("one");
    let seen = out.next_seq;
    writer.detach().unwrap();
    drop(writer);
    drop(out);
    // Output while no server is attached (typed on the descriptor this side still holds).
    type_into(&master, "echo t''wo\n");
    drop(master);
    std::thread::sleep(Duration::from_millis(300));
    assert!(alive(welcome.child_pid), "the program outlives its server");

    let socket = fugue_pty::holder::socket_path(&scratch.holders_dir(), "block:RE");
    let again = HolderLink::attach(&socket, &Hello::current("test-2"), Duration::from_secs(5)).unwrap();
    assert_eq!(again.welcome.child_pid, welcome.child_pid);
    assert!(again.welcome.end_seq > seen, "the holder kept reading while detached");
    let (writer, reader) = again.split().unwrap();
    // From where the last server stopped: only what it missed.
    let mut out = Stream::new(reader, seen);
    writer.resume(seen).unwrap();
    out.until_text("two");
    assert!(!out.text.contains("one"), "{:?}", out.text);

    writer.hangup().unwrap();
    assert!(wait_gone(welcome.child_pid, Duration::from_secs(5)), "hangup ends the program");
    assert!(wait_gone(welcome.holder_pid, Duration::from_secs(5)), "and the holder");
    scratch.assert_no_holders(Duration::from_secs(2));
}

#[test]
fn an_exit_while_no_server_is_attached_is_reported_to_the_next_one() {
    let scratch = Scratch::new("ex");
    let link = spawn(&scratch, "block:EX", &["/bin/sh", "-c", "echo bye; sleep 0.4; exit 7"], Duration::from_secs(60));
    let (writer, _out, master, welcome) = open(link);
    writer.detach().unwrap();
    drop((writer, master));
    assert!(wait_gone(welcome.child_pid, Duration::from_secs(5)));
    std::thread::sleep(Duration::from_millis(200));
    assert!(alive(welcome.holder_pid), "the holder keeps the exit for a server");

    let socket = fugue_pty::holder::socket_path(&scratch.holders_dir(), "block:EX");
    let again = HolderLink::attach(&socket, &Hello::current("test-2"), Duration::from_secs(5)).unwrap();
    assert_eq!(again.welcome.exit.as_ref().map(|e| e.code), Some(7));
    let (writer, reader) = again.split().unwrap();
    let mut out = Stream::new(reader, 0);
    writer.resume(0).unwrap();
    out.until("the exit after the output", |s| s.exit.is_some());
    assert!(out.text.contains("bye"), "{:?}", out.text);
    writer.exit_ack().unwrap();
    assert!(wait_gone(welcome.holder_pid, Duration::from_secs(5)), "the holder exits once a server took the exit");
    scratch.assert_no_holders(Duration::from_secs(2));
}

#[test]
fn a_holder_whose_program_exited_gives_up_on_servers_after_its_timeout() {
    let scratch = Scratch::new("or");
    let link = spawn(&scratch, "block:OR", &["/bin/sh", "-c", "exit 0"], Duration::from_millis(300));
    let (writer, _out, master, welcome) = open(link);
    writer.detach().unwrap();
    drop((writer, master));
    assert!(wait_gone(welcome.holder_pid, Duration::from_secs(5)), "gone after the orphan timeout");
    scratch.assert_no_holders(Duration::from_secs(2));
}

#[test]
fn a_server_speaking_only_newer_versions_is_refused_and_the_holder_keeps_running() {
    let scratch = Scratch::new("ve");
    let link = spawn(&scratch, "block:VE", &["/bin/cat"], Duration::from_secs(60));
    let (writer, _out, master, welcome) = open(link);
    writer.detach().unwrap();
    drop((writer, master));
    let socket = fugue_pty::holder::socket_path(&scratch.holders_dir(), "block:VE");
    let future = Hello { min_version: VERSION + 1, max_version: VERSION + 5, server_pid: 1, server_version: "future".into() };
    match HolderLink::attach(&socket, &future, Duration::from_secs(5)) {
        Err(HolderError::Refused(msg)) => assert!(msg.contains(&format!("{MIN_VERSION}..={VERSION}")), "{msg}"),
        Err(other) => panic!("expected a refusal, got {other}"),
        Ok(_) => panic!("expected a refusal"),
    }
    assert!(alive(welcome.holder_pid) && alive(welcome.child_pid), "a refused server changes nothing");
    // A server that speaks its version still gets it.
    let ok = HolderLink::attach(&socket, &Hello::current("now"), Duration::from_secs(5)).unwrap();
    let (writer, _reader) = ok.split().unwrap();
    writer.hangup().unwrap();
    assert!(wait_gone(welcome.holder_pid, Duration::from_secs(5)));
    scratch.assert_no_holders(Duration::from_secs(2));
}

#[test]
fn a_newer_servers_hello_takes_over_from_a_server_that_never_detached() {
    let scratch = Scratch::new("to");
    let link = spawn(&scratch, "block:TO", &["/bin/sh"], Duration::from_secs(60));
    let (old_writer, _old_out, master, welcome) = open(link);
    old_writer.resume(0).unwrap();
    // The old server is still connected (hung, say) when the next one comes.
    let socket = fugue_pty::holder::socket_path(&scratch.holders_dir(), "block:TO");
    let next = HolderLink::attach(&socket, &Hello::current("next"), Duration::from_secs(5)).unwrap();
    let (writer, reader) = next.split().unwrap();
    let mut out = Stream::new(reader, 0);
    writer.resume(0).unwrap();
    type_into(&master, "echo ta''ken\n");
    out.until_text("taken");
    writer.hangup().unwrap();
    drop(master);
    assert!(wait_gone(welcome.holder_pid, Duration::from_secs(5)));
    scratch.assert_no_holders(Duration::from_secs(2));
}

/// The holder is its own responsible process when disclaim is explicitly requested (macOS privacy
/// permissions of its programs are asked of the holder binary, not of whoever started the server),
/// and so is its program's. Staged strictly under `/tmp` with build-time `LC_RPATH` entries
/// removed and spawned from a clean `/tmp` `cwd` and `/usr/bin:/bin` environment so it never
/// touches macOS TCC-protected folders (e.g. `~/Documents`).
#[cfg(target_os = "macos")]
#[test]
fn a_holder_is_its_own_responsible_process() {
    if std::env::var_os("FUGUE_TEST_ISOLATED_TCC").is_none() {
        let scratch = Scratch::new("tcc");
        let isolated_exe = stage_isolated_server(&scratch.dir, "bin/fugue-server");
        let mut cmd = std::process::Command::new(std::env::current_exe().unwrap());
        configure_isolated_command(&mut cmd, &scratch.dir);
        let out = cmd
            .args(["--exact", "a_holder_is_its_own_responsible_process", "--nocapture"])
            .env("FUGUE_TEST_ISOLATED_TCC", "1")
            .env("FUGUE_TEST_ISOLATED_DIR", &scratch.dir)
            .env("FUGUE_TEST_ISOLATED_EXE", &isolated_exe)
            .output()
            .expect("run isolated responsibility subtest");
        scratch.assert_no_holders(Duration::from_secs(5));
        assert!(
            out.status.success(),
            "isolated responsibility subtest failed:\nstdout:\n{}\nstderr:\n{}",
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr)
        );
        return;
    }

    let dir = PathBuf::from(std::env::var_os("FUGUE_TEST_ISOLATED_DIR").unwrap());
    let exe_path = PathBuf::from(std::env::var_os("FUGUE_TEST_ISOLATED_EXE").unwrap());
    let holders_dir = dir.join("holders");
    std::fs::create_dir_all(&holders_dir).unwrap();
    let socket = fugue_pty::holder::socket_path(&holders_dir, "block:TCC");
    let mut req = request(&["/bin/cat"]);
    req.cwd = dir.clone();
    req.env = isolated_env(&dir);
    let link = spawn_holder(SpawnOptions {
        exe: &exe_path,
        socket: &socket,
        block_id: "block:TCC",
        request: req,
        ring_bytes: 64 * 1024,
        orphan_timeout: Duration::from_secs(60),
        extra: serde_json::json!({ "session_id": "session:T" }),
        log: Some(&dir.join("holders.log")),
        server_version: "test",
        disclaim_responsibility: true,
        cap_version: None,
        hang_up_when_orphaned: false,
        fingerprint_override: None,
    })
    .expect("holder starts");
    let (writer, _out, master, welcome) = open(link);
    let exe = std::fs::canonicalize(&exe_path).unwrap();
    let holder = fugue_pty::holder::responsible_executable(welcome.holder_pid).map(PathBuf::from);
    let program = fugue_pty::holder::responsible_executable(welcome.child_pid).map(PathBuf::from);
    let me = fugue_pty::holder::responsible_executable(std::process::id() as i32);
    writer.hangup().unwrap();
    drop(master);
    assert!(wait_gone(welcome.holder_pid, Duration::from_secs(5)));
    if me.is_none() {
        eprintln!("responsibility cannot be read here; skipped");
        return;
    }
    let canon = |p: Option<PathBuf>| p.and_then(|p| std::fs::canonicalize(p).ok());
    assert_eq!(canon(holder), Some(exe.clone()), "the holder answers for itself");
    assert_eq!(canon(program), Some(exe), "and for its program");
}

/// Protocol 2: a successor holder takes the program over (master, pid, ring with its numbers);
/// the old holder exits, the program runs on, reparented, and the successor reports its exit
/// without knowing the code.
#[test]
fn a_successor_takes_the_program_over_from_a_running_holder() {
    let scratch = Scratch::new("succ");
    let link = spawn(&scratch, "block:SUCC", &["/bin/sh"], Duration::from_secs(60));
    let (writer, mut out, master, welcome) = open(link);
    writer.resume(0).unwrap();
    type_into(&master, "echo be''fore\n");
    out.until_text("before");
    drop(writer);
    drop(out);

    let socket = fugue_pty::holder::socket_path(&scratch.holders_dir(), "block:SUCC");
    let exe = server_exe();
    let successor = fugue_pty::holder::spawn_successor(fugue_pty::holder::AdoptOptions {
        exe: &exe,
        socket: &socket,
        block_id: "block:SUCC",
        log: Some(&scratch.dir.join("holders.log")),
        server_version: "test",
        disclaim_responsibility: fugue_pty::holder::should_disclaim_responsibility(&exe),
    })
    .expect("the successor takes over");
    let next = successor.welcome.clone();
    assert!(next.adopted);
    assert_eq!(next.child_pid, welcome.child_pid);
    assert_ne!(next.holder_pid, welcome.holder_pid);
    assert!(wait_gone(welcome.holder_pid, Duration::from_secs(5)), "the old holder exits");
    assert!(alive(welcome.child_pid), "the program runs on");
    let meta: fugue_pty::holder::HolderMeta =
        serde_json::from_slice(&std::fs::read(scratch.holders_dir().join("SUCC.json")).unwrap()).unwrap();
    assert_eq!(meta.holder_pid, next.holder_pid, "the metadata names the successor");

    // The ring came along with its numbers: from 0 it has what the old holder read.
    let (writer, mut out, master2, _) = open(successor);
    writer.resume(0).unwrap();
    out.until_text("before");
    type_into(&master2, "echo af''ter\n");
    out.until_text("after");
    drop(master);
    type_into(&master2, "exit 9\n");
    out.until("the exit", |s| s.exit.is_some());
    let exit = out.exit.clone().unwrap();
    assert!(exit.unknown && exit.code == -1, "{exit:?}");
    writer.exit_ack().unwrap();
    drop(master2);
    assert!(wait_gone(next.holder_pid, Duration::from_secs(5)), "the successor exits once its exit is taken");
    scratch.assert_no_holders(Duration::from_secs(2));
}

/// Concurrent tabs start in one process. A terminal whose server doesn't drain any
/// output must not block starting, talking to or hanging up the other terminals.
#[test]
fn a_stalled_terminal_does_not_block_other_tabs_in_the_same_host() {
    let scratch = Scratch::new("many");
    let limit = Duration::from_secs(10);
    let flood = spawn(&scratch, "block:BUSY", &["/usr/bin/yes"], limit);
    let host = flood.welcome.holder_pid;
    let (busy, _unread) = flood.split().unwrap();
    busy.resume(0).unwrap();
    let links = std::thread::scope(|scope| {
        let pending: Vec<_> = (0..12).map(|i| {
            let scratch = &scratch;
            scope.spawn(move || spawn(scratch, &format!("block:T{i}"), &["/bin/cat"], limit))
        }).collect();
        pending.into_iter().map(|t| t.join().unwrap()).collect::<Vec<_>>()
    });
    assert_eq!(scratch.holder_pids(), vec![host]);
    let mut closing = Vec::new();
    for (i, link) in links.into_iter().enumerate() {
        let (writer, mut out, master, welcome) = open(link);
        assert_eq!(welcome.holder_pid, host);
        writer.resume(0).unwrap();
        let text = format!("private-{i:02}");
        type_into(&master, &format!("{text}\n"));
        out.until_text(&text);
        assert!(out.text.lines().all(|line| line == text), "crossed streams: {:?}", out.text);
        writer.hangup().unwrap();
        closing.push((writer, out, master));
    }
    busy.hangup().unwrap();
    scratch.assert_no_holders(limit);
}

#[test]
fn concurrent_first_opens_share_one_host_and_a_failed_spawn_is_local() {
    let scratch = Scratch::new("first");
    let limit = Duration::from_secs(10);
    let links = std::thread::scope(|scope| {
        let barrier = std::sync::Arc::new(std::sync::Barrier::new(8));
        let tasks: Vec<_> = (0..8).map(|i| {
            let barrier = barrier.clone();
            let scratch = &scratch;
            scope.spawn(move || {
                barrier.wait();
                spawn(scratch, &format!("block:B{i}"), &["/bin/cat"], limit)
            })
        }).collect();
        tasks.into_iter().map(|t| t.join().unwrap()).collect::<Vec<_>>()
    });
    let host = links[0].welcome.holder_pid;
    assert!(links.iter().all(|l| l.welcome.holder_pid == host));
    let socket = fugue_pty::holder::socket_path(&scratch.holders_dir(), "block:BAD");
    let exe = server_exe();
    let result = spawn_holder(SpawnOptions {
        exe: &exe, socket: &socket, block_id: "block:BAD",
        request: request(&["/nonexistent/fugue-missing-program"]),
        ring_bytes: 4096, orphan_timeout: limit, extra: serde_json::Value::Null, log: None,
        server_version: "test", disclaim_responsibility: fugue_pty::holder::should_disclaim_responsibility(&exe), cap_version: None,
        hang_up_when_orphaned: false, fingerprint_override: None,
    });
    assert!(matches!(result, Err(HolderError::SpawnFailed(_))));
    assert_eq!(scratch.holder_pids(), vec![host]);
    for link in links {
        assert!(alive(link.welcome.child_pid));
        link.split().unwrap().0.hangup().unwrap();
    }
    scratch.assert_no_holders(limit);
}
