use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProcessSnapshot {
    pub pid: i32,
    pub foreground_pid: i32,
    pub foreground_group: i32,
    pub program_name: String,
    pub cwd: String,
    pub interactive_shell: bool,
    /// Whether the foreground group reads the terminal's input raw
    /// ([`foreground_reads_raw_input`]). None when it cannot be told (Windows, no pty).
    #[serde(default)]
    pub raw_input: Option<bool>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AgentSessionHint {
    pub agent: String,
    pub session_id: String,
    pub data_dir: String,
}

/// Inspect foreground process metadata from a PTY master fd and root shell PID.
pub fn inspect_process(master_fd: Option<i32>, child_pid: i32) -> ProcessSnapshot {
    #[cfg(target_os = "macos")]
    {
        macos::inspect_process(master_fd, child_pid)
    }
    #[cfg(target_os = "linux")]
    {
        linux::inspect_process(master_fd, child_pid)
    }
    #[cfg(target_os = "windows")]
    {
        let _ = master_fd;
        windows::inspect_process(child_pid)
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux", target_os = "windows")))]
    {
        let _ = master_fd;
        ProcessSnapshot {
            pid: child_pid,
            foreground_pid: child_pid,
            foreground_group: child_pid,
            ..Default::default()
        }
    }
}

/// Whether process group `group` is the terminal's foreground group and reads its input raw:
/// neither line-buffered nor echoed (`ICANON` and `ECHO` both off). A terminal UI does that (an
/// agent's, an editor's, a shell's line editor); a command that only prints, or asks for a line
/// or a password, does not. None when it cannot be told (no pty, Windows, `tcgetattr` failed).
///
/// The mode belongs to the terminal, not to a program, so the foreground group is read before
/// and after it: a mode the shell's line editor set once the command had finished is not
/// credited to the command. (A shell hands the terminal over in cooked mode and takes it back
/// before its line editor starts.)
pub fn foreground_reads_raw_input(master_fd: Option<i32>, group: i32) -> Option<bool> {
    #[cfg(unix)]
    {
        let fd = master_fd?;
        if group <= 0 {
            return None;
        }
        if unsafe { libc::tcgetpgrp(fd) } != group {
            return Some(false);
        }
        let mut termios = std::mem::MaybeUninit::<libc::termios>::uninit();
        if unsafe { libc::tcgetattr(fd, termios.as_mut_ptr()) } != 0 {
            return None;
        }
        let termios = unsafe { termios.assume_init() };
        let raw = termios.c_lflag & (libc::ICANON | libc::ECHO) == 0;
        Some(raw && unsafe { libc::tcgetpgrp(fd) } == group)
    }
    #[cfg(not(unix))]
    {
        let _ = (master_fd, group);
        None
    }
}

/// The arguments a process was started with (argv[0] first), at most [`MAX_ARGV`] of them, each
/// cut to [`MAX_ARG_LEN`] bytes. Empty when they cannot be read (another user's process, Windows).
///
/// Read only when a block's foreground process changes (fugue-server): it tells Cursor's CLI,
/// which runs as `node` with argv[0] `agent` or `cursor-agent`, from any other node program.
pub fn read_process_argv(pid: i32) -> Vec<String> {
    #[cfg(target_os = "macos")]
    {
        macos::read_proc_argv(pid)
    }
    #[cfg(target_os = "linux")]
    {
        linux::read_proc_argv(pid)
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        let _ = pid;
        Vec::new()
    }
}

/// Every argument process `pid` was started with (argv[0] first), whole, unlike
/// [`read_process_argv`]'s: for an option that may stand behind others, or name a long path. None
/// when they cannot be read.
pub fn read_process_args(pid: i32) -> Option<Vec<String>> {
    #[cfg(target_os = "macos")]
    let args = macos::read_procargs2(pid).and_then(|buf| procargs2_args(&buf).map(|(argc, rest)| nul_args(rest, argc)));
    #[cfg(target_os = "linux")]
    let args = std::fs::read(format!("/proc/{pid}/cmdline")).ok().map(|bytes| nul_args(bytes.strip_suffix(b"\0").unwrap_or(&bytes), usize::MAX));
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    let args = {
        let _ = pid;
        None::<Vec<String>>
    };
    args.filter(|args| args.first().is_some_and(|program| !program.is_empty()))
}

/// The value of `name` in the environment process `pid` was started with (what it got at `exec`;
/// a later `setenv` in the process is not seen): `Some(None)` when that environment has no such
/// variable, `None` when it cannot be read (another user's process, one that has ended, an
/// Apple platform binary such as `/bin/zsh` on macOS, Windows). Read from `KERN_PROCARGS2` on
/// macOS, `/proc/<pid>/environ` on Linux.
///
/// Claude Code keeps its sessions and logs where its own `CLAUDE_CONFIG_DIR` says, which a
/// wrapper or an inline assignment sets for that process only.
pub fn read_process_env_var(pid: i32, name: &str) -> Option<Option<String>> {
    if pid <= 0 || name.is_empty() {
        return None;
    }
    #[cfg(target_os = "macos")]
    {
        macos::read_procargs2(pid).and_then(|buf| procargs2_env_var(&buf, name))
    }
    #[cfg(target_os = "linux")]
    {
        let bytes = std::fs::read(format!("/proc/{pid}/environ")).ok()?;
        Some(env_var_in(bytes.split(|&b| b == 0), name))
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        None
    }
}

/// `pgrp` (the foreground job's leader), `pid` (the terminal's own process), then the job's other
/// members by pid, each once: the processes a terminal's program may be, in the order the app
/// visits them (`tc_process_group_foreach_pid`). A wrapper script that did not `exec` leaves the
/// program it started a member of its job.
pub fn job_pids(pid: i32, pgrp: i32) -> Vec<i32> {
    let mut pids: Vec<i32> = Vec::new();
    for candidate in [pgrp, pid].into_iter().chain(process_group_members(pgrp)) {
        if candidate > 0 && !pids.contains(&candidate) {
            pids.push(candidate);
        }
    }
    pids
}

/// Whether foreground process group `pgrp` contains any live process other than `exclude_pid`
/// (e.g. a non-job-control shell running a child command in the same process group).
pub fn pgrp_has_other_members(pgrp: i32, exclude_pid: i32) -> bool {
    if pgrp <= 0 {
        return false;
    }
    #[cfg(target_os = "macos")]
    {
        macos::pgrp_members(pgrp).into_iter().any(|p| p != exclude_pid)
    }
    #[cfg(target_os = "linux")]
    {
        linux::pgrp_members(pgrp).into_iter().any(|p| p != exclude_pid)
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        let _ = exclude_pid;
        false
    }
}

/// Whether `program_name` started with `argv` is an interactive shell sitting at its prompt
/// rather than a `-c` command invocation or script runner (e.g. `sh -c "while :; ..."` or
/// `bash ./build.sh`). When `argv` is empty (unavailable on the platform), falls back to
/// [`is_known_shell`].
pub fn is_interactive_shell_argv(program_name: &str, argv: &[String]) -> bool {
    if !is_known_shell(program_name) {
        return false;
    }
    if argv.len() <= 1 {
        return true;
    }
    let normalized = program_name
        .trim()
        .rsplit(['/', '\\'])
        .next()
        .unwrap_or("")
        .trim_start_matches('-')
        .to_ascii_lowercase();
    let base = normalized.strip_suffix(".exe").unwrap_or(&normalized);
    if matches!(base, "pwsh" | "powershell") {
        for arg in &argv[1..] {
            let lower = arg.to_ascii_lowercase();
            if matches!(
                lower.as_str(),
                "-c" | "-command" | "-encodedcommand" | "-enc" | "-f" | "-file"
            ) {
                return false;
            }
        }
        return true;
    }
    if base == "cmd" {
        for arg in &argv[1..] {
            let lower = arg.to_ascii_lowercase();
            if lower == "/c" || lower == "/k" {
                return false;
            }
        }
        return true;
    }
    let mut interactive = false;
    let mut cmd = false;
    let mut script = false;
    let mut skip = false;
    let mut stdin_script = false;
    let mut options = true;
    for arg in &argv[1..] {
        let p = arg.as_str();
        if !options {
            if !stdin_script {
                script = true;
            }
        } else if p == "--" {
            options = false;
        } else if skip {
            skip = false;
        } else if p == "--interactive" {
            interactive = true;
        } else if matches!(p, "--rcfile" | "--init-file" | "-o" | "-O" | "+o") {
            skip = true;
        } else if p.starts_with('-') && p.len() > 1 && !p.starts_with("--") {
            let flags = &p[1..];
            if flags.contains('i') {
                interactive = true;
            }
            if flags.contains('c') {
                cmd = true;
                skip = true;
            }
            if flags.contains('s') {
                stdin_script = true;
            }
        } else if !p.starts_with('-') && !stdin_script {
            script = true;
        }
    }
    !cmd && (interactive || (!script && !stdin_script))
}

/// The file a process runs, links resolved (`proc_pidpath`, `/proc/<pid>/exe`); None when it
/// cannot be read. Read only when a block's foreground program changes and its name is one the
/// app does not know (a versioned install such as `…/claude/versions/2.1.325`).
pub fn executable_path(pid: i32) -> Option<String> {
    if pid <= 0 {
        return None;
    }
    #[cfg(target_os = "macos")]
    {
        macos::executable_path(pid)
    }
    #[cfg(target_os = "linux")]
    {
        std::fs::read_link(format!("/proc/{pid}/exe")).ok().map(|p| p.to_string_lossy().into_owned())
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        None
    }
}

/// How many arguments [`read_process_argv`] returns at most.
pub const MAX_ARGV: usize = 8;
/// How long each argument [`read_process_argv`] returns may be.
pub const MAX_ARG_LEN: usize = 512;

/// argv from `KERN_PROCARGS2`'s layout: `argc` (native-endian i32), the executable path, NUL
/// padding, then `argc` NUL-terminated arguments (then the environment, not read).
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
pub(crate) fn parse_procargs2(buf: &[u8]) -> Vec<String> {
    procargs2_args(buf).map(|(argc, rest)| split_nul_args(rest, argc.min(MAX_ARGV))).unwrap_or_default()
}

/// How many arguments a `KERN_PROCARGS2` buffer holds, and the bytes from the first one on.
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
fn procargs2_args(buf: &[u8]) -> Option<(usize, &[u8])> {
    let argc = i32::from_ne_bytes(buf.get(..4)?.try_into().ok()?).max(0) as usize;
    // The executable path, then the NUL padding after it.
    let rest = &buf[4..];
    let rest = &rest[rest.iter().position(|&b| b == 0)?..];
    let start = rest.iter().position(|&b| b != 0).unwrap_or(rest.len());
    Some((argc, &rest[start..]))
}

/// `name`'s value in the environment strings of a `KERN_PROCARGS2` buffer, which follow its
/// `argc` arguments up to the first empty string (then NUL padding and the kernel's own
/// `key=value` strings). `Some(None)` when the variable is not set; `None` when the buffer has no
/// such layout or ends with the arguments: macOS withholds everything after them for Apple's
/// platform binaries (`/bin/zsh`, `/bin/sleep`), so their environment is unknown, not empty.
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
pub(crate) fn procargs2_env_var(buf: &[u8], name: &str) -> Option<Option<String>> {
    let (argc, rest) = procargs2_args(buf)?;
    let mut strings = rest.split(|&b| b == 0);
    for _ in 0..argc {
        strings.next()?;
    }
    let after_args: Vec<&[u8]> = strings.collect();
    if after_args.iter().all(|s| s.is_empty()) {
        return None;
    }
    Some(env_var_in(after_args.into_iter().take_while(|s| !s.is_empty()), name))
}

/// The value of the first `name=value` among `entries` (environment strings).
#[cfg_attr(not(any(target_os = "macos", target_os = "linux")), allow(dead_code))]
pub(crate) fn env_var_in<'a>(entries: impl Iterator<Item = &'a [u8]>, name: &str) -> Option<String> {
    let key = name.as_bytes();
    entries
        .filter(|entry| entry.len() > key.len() && entry[key.len()] == b'=' && entry.starts_with(key))
        .map(|entry| String::from_utf8_lossy(&entry[key.len() + 1..]).into_owned())
        .next()
}

/// The first `count` NUL-terminated strings of `bytes`, whole.
#[cfg_attr(not(any(target_os = "macos", target_os = "linux")), allow(dead_code))]
fn nul_args(bytes: &[u8], count: usize) -> Vec<String> {
    bytes.split(|&b| b == 0).take(count).map(|arg| String::from_utf8_lossy(arg).into_owned()).collect()
}

/// The first `count` NUL-terminated strings of `bytes` (Linux's `/proc/<pid>/cmdline`).
pub(crate) fn split_nul_args(bytes: &[u8], count: usize) -> Vec<String> {
    bytes
        .split(|&b| b == 0)
        .take(count)
        .map(|arg| {
            let arg = &arg[..arg.len().min(MAX_ARG_LEN)];
            String::from_utf8_lossy(arg).into_owned()
        })
        .collect()
}

/// Cursor's CLI as the kernel names it: `cursor-agent`, or `node` / `agent` for the launcher that
/// runs its bundled node with argv[0] `agent` or `cursor-agent`.
/// An unknown program name (empty) may be Cursor too: its chat store, in Cursor's own data
/// directory, says so whatever argv0 was.
fn may_be_cursor(lower_program: &str) -> bool {
    lower_program.contains("cursor")
        || lower_program == "agent"
        || lower_program == "node"
        || lower_program.is_empty()
}

/// Discover open Coding Agent session descriptors (Antigravity / Codex / Cursor) for a foreground process.
pub fn locate_agent_session_from_process(
    program_name: &str,
    pid: i32,
    pgrp: i32,
) -> Option<AgentSessionHint> {
    #[cfg(target_os = "macos")]
    {
        macos::locate_agent_session(program_name, pid, pgrp)
    }
    #[cfg(target_os = "linux")]
    {
        linux::locate_agent_session(program_name, pid, pgrp)
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        let _ = (program_name, pid, pgrp);
        None
    }
}

/// The paths a process holds open, its most recently opened descriptor first, then those of the
/// other members of process group `pgrp` (each also newest first). Agents' title and session
/// lookups match lock files, rollouts and chat stores in these paths. Empty where the platform
/// does not expose another process's open files (Windows).
pub fn open_paths_of_group(pid: i32, pgrp: i32) -> Vec<String> {
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    {
        let mut out = Vec::new();
        let mut visited = Vec::new();
        if pid > 0 {
            out.extend(open_paths_newest_first(pid));
            visited.push(pid);
        }
        #[cfg(target_os = "macos")]
        let members = macos::pgrp_members(pgrp);
        #[cfg(target_os = "linux")]
        let members = linux::pgrp_members(pgrp);
        for member in members {
            if !visited.contains(&member) {
                visited.push(member);
                out.extend(open_paths_newest_first(member));
            }
        }
        out
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        let _ = (pid, pgrp);
        Vec::new()
    }
}

/// The processes of process group `pgrp` (a terminal's foreground job: an agent's CLI and the
/// programs it runs). Empty where the platform does not list them (Windows).
pub fn process_group_members(pgrp: i32) -> Vec<i32> {
    #[cfg(target_os = "macos")]
    {
        macos::pgrp_members(pgrp)
    }
    #[cfg(target_os = "linux")]
    {
        linux::pgrp_members(pgrp)
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        let _ = pgrp;
        Vec::new()
    }
}

/// The paths one process holds open, its most recently opened (highest) descriptor first.
pub fn open_paths_of_process(pid: i32) -> Vec<String> {
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    {
        open_paths_newest_first(pid)
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        let _ = pid;
        Vec::new()
    }
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn open_paths_newest_first(pid: i32) -> Vec<String> {
    #[cfg(target_os = "macos")]
    let mut paths = macos::read_proc_open_paths(pid);
    #[cfg(target_os = "linux")]
    let mut paths = linux::read_proc_open_paths(pid);
    paths.sort_by(|a, b| b.0.cmp(&a.0));
    paths.into_iter().map(|(_, path)| path).collect()
}

/// The working directory and start time (seconds since the Unix epoch) of `pid`, else of the
/// first member of process group `pgrp` that has them. `(None, None)` when unreadable; Windows
/// reports the directory only.
pub fn process_cwd_and_start_time(pid: i32, pgrp: i32) -> (Option<String>, Option<f64>) {
    #[cfg(target_os = "macos")]
    {
        macos::cwd_and_start_time(pid, pgrp)
    }
    #[cfg(target_os = "linux")]
    {
        linux::cwd_and_start_time(pid, pgrp)
    }
    #[cfg(target_os = "windows")]
    {
        let target = if pid > 0 { pid } else { pgrp };
        (windows::cwd_of(target), None)
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux", target_os = "windows")))]
    {
        let _ = (pid, pgrp);
        (None, None)
    }
}

/// Whether a process with this pid exists (and may be signalled or queried by this user).
pub fn process_is_alive(pid: i32) -> bool {
    if pid <= 0 {
        return false;
    }
    #[cfg(unix)]
    {
        let rc = unsafe { libc::kill(pid, 0) };
        rc == 0 || std::io::Error::last_os_error().raw_os_error() == Some(libc::EPERM)
    }
    #[cfg(target_os = "windows")]
    {
        windows::is_alive(pid as u32)
    }
    #[cfg(not(any(unix, target_os = "windows")))]
    {
        false
    }
}

pub fn is_known_shell(name: &str) -> bool {
    let file_name = name
        .trim()
        .rsplit(['/', '\\'])
        .next()
        .unwrap_or("")
        .trim_start_matches('-');
    let lower = file_name.to_ascii_lowercase();
    let trimmed = lower.strip_suffix(".exe").unwrap_or(&lower);
    matches!(
        trimmed,
        "sh" | "bash"
            | "zsh"
            | "fish"
            | "dash"
            | "ksh"
            | "csh"
            | "tcsh"
            | "nu"
            | "xonsh"
            | "pwsh"
            | "powershell"
            | "cmd"
    )
}

/// Native agent executable names that can own a terminal while running
/// helper processes. The caller passes a basename, without command arguments.
pub fn is_coding_agent_program(file: &str) -> bool {
    let lower = file
        .trim_start_matches('-')
        .to_ascii_lowercase();
    matches!(
        lower.strip_suffix(".exe").unwrap_or(&lower),
        "claude"
            | "codex"
            | "trae"
            | "traex"
            | "trae-cli"
            | "trae-agent"
            | "agy"
            | "antigravity"
            | "cursor-agent"
            | "gemini"
            | "grok"
    )
}

/// A program that starts the command it is given as a child, in its own process group, and
/// waits for it (`sudo codex`, `time claude`, `caffeinate -i codex`): what runs is the child.
/// Wrappers that exec their command (`env`, `nice`, `nohup`) leave nothing to look through.
pub fn is_forking_launcher(name: &str) -> bool {
    let base = name.trim().rsplit(['/', '\\']).next().unwrap_or("").to_ascii_lowercase();
    matches!(base.as_str(), "sudo" | "doas" | "time" | "caffeinate" | "timeout" | "gtimeout")
}

/// A member of the foreground process group: pid, parent pid, kernel name.
pub type GroupMember = (i32, i32, String);

/// Which member of the terminal's foreground process group really runs, when its leader only
/// launched it: a shell running a script or a command (a shell function's wrapper such as
/// `sh /usr/bin/command codex`, `sh -c '… claude'`), or a forking launcher
/// ([`is_forking_launcher`]). Found by following the parent links down from `leader` through
/// shells and launchers to the first real program: at each step the oldest child (lowest pid)
/// that is neither, else the oldest shell or launcher child to look through. What that program
/// starts itself in the same group (an agent's MCP servers, tools, helpers coming and going) is
/// below it and never taken for it. None keeps the leader.
///
/// An interactive shell at its prompt keeps its name: helpers it runs in its own group (a prompt
/// renderer, a git status daemon) are not what runs in the terminal. `leader_interactive` reads
/// the leader's arguments, so it is asked only for a shell leader with a program below it.
pub fn launched_member(
    leader_pid: i32,
    leader: &str,
    members: &[GroupMember],
    leader_interactive: impl FnOnce() -> bool,
) -> Option<i32> {
    let shell = is_known_shell(leader);
    if !shell && !is_forking_launcher(leader) {
        return None;
    }
    let launcher = |name: &str| is_known_shell(name) || is_forking_launcher(name);
    let mut current = leader_pid;
    let mut seen = vec![leader_pid];
    let candidate = loop {
        let mut children: Vec<&GroupMember> =
            members.iter().filter(|(pid, ppid, name)| *ppid == current && !seen.contains(pid) && !name.is_empty()).collect();
        children.sort_by_key(|(pid, _, _)| *pid);
        if let Some((pid, _, _)) = children.iter().find(|(_, _, name)| !launcher(name)) {
            break *pid;
        }
        let (next, _, _) = children.first()?;
        seen.push(*next);
        current = *next;
    };
    if shell && leader_interactive() {
        return None;
    }
    Some(candidate)
}

pub fn is_powershell(name: &str) -> bool {
    let file_name = name
        .trim()
        .rsplit(['/', '\\'])
        .next()
        .unwrap_or("")
        .trim_start_matches('-');
    let lower = file_name.to_ascii_lowercase();
    let trimmed = lower.strip_suffix(".exe").unwrap_or(&lower);
    matches!(trimmed, "pwsh" | "powershell")
}

/// Parse the process group ID (`pgrp`, 5th field) from a Linux `/proc/<pid>/stat` line.
/// Handles process names containing spaces or nested parentheses by locating the last `')'`.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub(crate) fn parse_proc_stat_pgrp(stat_line: &str) -> Option<i32> {
    let rparen = stat_line.rfind(')')?;
    let after = stat_line.get(rparen + 1..)?.trim();
    // Fields after ')': state(0), ppid(1), pgrp(2), ...
    let mut parts = after.split_whitespace();
    let _state = parts.next()?;
    let _ppid = parts.next()?;
    parts.next()?.parse::<i32>().ok()
}

/// The parent pid (4th field) of a Linux `/proc/<pid>/stat` line.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub(crate) fn parse_proc_stat_ppid(stat_line: &str) -> Option<i32> {
    let rparen = stat_line.rfind(')')?;
    let mut parts = stat_line.get(rparen + 1..)?.split_whitespace();
    let _state = parts.next()?;
    parts.next()?.parse::<i32>().ok()
}

/// The start time field (22nd, clock ticks after boot) of a Linux `/proc/<pid>/stat` line.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub(crate) fn parse_proc_stat_start_ticks(stat_line: &str) -> Option<u64> {
    let rparen = stat_line.rfind(')')?;
    // Fields after ')' start at field 3 (state); starttime is field 22.
    stat_line
        .get(rparen + 1..)?
        .split_whitespace()
        .nth(22 - 3)?
        .parse::<u64>()
        .ok()
}

/// Shared matcher extracting Antigravity / Codex / TRAE / Cursor session hints from open file paths.
pub(crate) fn extract_agent_hint_from_paths(
    program_name: &str,
    paths: &[(i32, String)],
) -> Option<AgentSessionHint> {
    let lower = program_name.to_lowercase();
    if lower.contains("agy") || lower.contains("antigravity") {
        for (_, path) in paths {
            let norm = path.replace('\\', "/");
            if let Some(pos) = norm.find("/presence/") {
                let tail = &norm[pos + "/presence/".len()..];
                if let Some(id) = tail.strip_suffix(".lock") {
                    if !id.is_empty() && !id.contains('/') {
                        return Some(AgentSessionHint {
                            agent: "agy".to_string(),
                            session_id: id.to_string(),
                            data_dir: norm[..pos].to_string(),
                        });
                    }
                }
            }
        }
    }
    if lower.contains("codex") || lower.contains("trae") {
        for (_, path) in paths {
            let norm = path.replace('\\', "/");
            for prefix in ["/thread-writer-locks/", "/thread-lifecycle-locks/"] {
                if let Some(pos) = norm.find(prefix) {
                    let tail = &norm[pos + prefix.len()..];
                    if let Some(id) = tail.strip_suffix(".lock") {
                        if id.len() == 36 {
                            return Some(AgentSessionHint {
                                agent: if lower.contains("trae") {
                                    "traex".to_string()
                                } else {
                                    "codex".to_string()
                                },
                                session_id: id.to_string(),
                                data_dir: norm[..pos].to_string(),
                            });
                        }
                    }
                }
            }
        }
    }
    if may_be_cursor(&lower) {
        // Under `node`/`agent` only Cursor's own data directory counts (another node program
        // could keep some other `chats/…/store.db` open).
        let named_cursor = lower.contains("cursor");
        let mut best: Option<(i32, String)> = None;
        for (fd, path) in paths {
            let norm = path.replace('\\', "/");
            if !named_cursor && !norm.to_lowercase().contains("/.cursor/") {
                continue;
            }
            if norm.contains("/chats/")
                && (norm.ends_with("/store.db")
                    || norm.ends_with("/store.db-wal")
                    || norm.ends_with("/store.db-shm"))
            {
                let normalized = norm
                    .trim_end_matches("-wal")
                    .trim_end_matches("-shm")
                    .to_string();
                if best.as_ref().map(|b| *fd > b.0).unwrap_or(true) {
                    best = Some((*fd, normalized));
                }
            }
        }
        if let Some((_, store_path)) = best {
            let parts: Vec<&str> = store_path.split('/').collect();
            if parts.len() >= 3 {
                let chat_id = parts[parts.len() - 2].to_string();
                return Some(AgentSessionHint {
                    agent: "cursor".to_string(),
                    session_id: chat_id,
                    data_dir: store_path,
                });
            }
        }
    }
    None
}

#[cfg(target_os = "macos")]
mod macos {
    use super::*;
    use std::ffi::CStr;

    const PROC_PIDVNODEPATHINFO: libc::c_int = 9;
    const PROC_PIDLISTFDS: libc::c_int = 1;
    const PROC_PIDFDVNODEPATHINFO: libc::c_int = 2;
    const PROX_FDTYPE_VNODE: u32 = 1;
    const PROC_PGRP_ONLY: u32 = 2;

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct ProcFdInfo {
        proc_fd: i32,
        proc_fdtype: u32,
    }

    extern "C" {
        fn proc_name(pid: libc::c_int, buffer: *mut libc::c_void, buffersize: u32) -> libc::c_int;
        fn proc_pidinfo(
            pid: libc::c_int,
            flavor: libc::c_int,
            arg: u64,
            buffer: *mut libc::c_void,
            buffersize: libc::c_int,
        ) -> libc::c_int;
        fn proc_pidfdinfo(
            pid: libc::c_int,
            fd: libc::c_int,
            flavor: libc::c_int,
            buffer: *mut libc::c_void,
            buffersize: libc::c_int,
        ) -> libc::c_int;
        fn proc_listpids(
            r#type: u32,
            typeinfo: u32,
            buffer: *mut libc::c_void,
            buffersize: libc::c_int,
        ) -> libc::c_int;
        fn proc_pidpath(pid: libc::c_int, buffer: *mut libc::c_void, buffersize: u32) -> libc::c_int;
    }

    pub(super) fn executable_path(pid: i32) -> Option<String> {
        // PROC_PIDPATHINFO_MAXSIZE
        let mut buf = vec![0u8; 4 * libc::PATH_MAX as usize];
        let len = unsafe { proc_pidpath(pid, buf.as_mut_ptr() as *mut libc::c_void, buf.len() as u32) };
        if len <= 0 {
            return None;
        }
        buf.truncate(len as usize);
        Some(String::from_utf8_lossy(&buf).into_owned())
    }

    fn read_proc_name(pid: i32) -> String {
        if pid <= 0 {
            return String::new();
        }
        let mut buf = [0u8; 256];
        let len = unsafe { proc_name(pid, buf.as_mut_ptr() as *mut libc::c_void, buf.len() as u32) };
        if len <= 0 {
            return String::new();
        }
        let nul = buf.iter().position(|&b| b == 0).unwrap_or(len as usize);
        String::from_utf8_lossy(&buf[..nul]).into_owned()
    }

    fn read_proc_cwd(pid: i32) -> Option<String> {
        if pid <= 0 {
            return None;
        }
        // `struct proc_vnodepathinfo` on macOS arm64/x86_64 is 2352 bytes:
        // pvi_cdir (vnode_info_path, 1176 bytes: vi_info 152 bytes + vip_path 1024 bytes)
        // pvi_rdir (vnode_info_path, 1176 bytes)
        let mut buf = [0u8; 2352];
        let ret = unsafe {
            proc_pidinfo(
                pid,
                PROC_PIDVNODEPATHINFO,
                0,
                buf.as_mut_ptr() as *mut libc::c_void,
                buf.len() as libc::c_int,
            )
        };
        if ret != buf.len() as libc::c_int {
            return None;
        }
        let path_slice = &buf[152..152 + 1024];
        let nul = path_slice.iter().position(|&b| b == 0)?;
        if nul == 0 {
            return None;
        }
        Some(String::from_utf8_lossy(&path_slice[..nul]).into_owned())
    }

    pub(crate) fn read_proc_open_paths(pid: i32) -> Vec<(i32, String)> {
        if pid <= 0 {
            return Vec::new();
        }
        let cap = unsafe { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, std::ptr::null_mut(), 0) };
        if cap <= 0 || cap > 4 * 1024 * 1024 {
            return Vec::new();
        }
        let count = (cap as usize) / std::mem::size_of::<ProcFdInfo>();
        let mut fds = vec![
            ProcFdInfo {
                proc_fd: 0,
                proc_fdtype: 0,
            };
            count
        ];
        let bytes = unsafe {
            proc_pidinfo(
                pid,
                PROC_PIDLISTFDS,
                0,
                fds.as_mut_ptr() as *mut libc::c_void,
                cap,
            )
        };
        if bytes <= 0 {
            return Vec::new();
        }
        let actual = (bytes as usize) / std::mem::size_of::<ProcFdInfo>();
        let mut paths = Vec::new();
        // `struct vnode_fdinfowithpath` = proc_fileinfo (24: openflags, status, offset, type,
        // guardflags) + vnode_info_path (1176) = 1200 bytes; vip_path starts at 24 + 152 = 176.
        // (It used 1232/208 before, so the kernel's 1200-byte answer never matched and no open
        // file was ever reported on macOS.)
        let mut vbuf = [0u8; 1200];
        for fd_info in &fds[..actual] {
            if fd_info.proc_fdtype != PROX_FDTYPE_VNODE {
                continue;
            }
            let r = unsafe {
                proc_pidfdinfo(
                    pid,
                    fd_info.proc_fd,
                    PROC_PIDFDVNODEPATHINFO,
                    vbuf.as_mut_ptr() as *mut libc::c_void,
                    vbuf.len() as libc::c_int,
                )
            };
            if r != vbuf.len() as libc::c_int {
                continue;
            }
            let pslice = &vbuf[176..176 + 1024];
            if let Some(nul) = pslice.iter().position(|&b| b == 0) {
                if nul > 0 {
                    paths.push((
                        fd_info.proc_fd,
                        String::from_utf8_lossy(&pslice[..nul]).into_owned(),
                    ));
                }
            }
        }
        paths
    }

    pub(crate) fn pgrp_members(pgrp: i32) -> Vec<i32> {
        if pgrp <= 0 {
            return Vec::new();
        }
        let cap = unsafe { proc_listpids(PROC_PGRP_ONLY, pgrp as u32, std::ptr::null_mut(), 0) };
        if cap <= 0 {
            return Vec::new();
        }
        let mut pids = vec![0i32; (cap as usize) / std::mem::size_of::<i32>()];
        let bytes = unsafe {
            proc_listpids(
                PROC_PGRP_ONLY,
                pgrp as u32,
                pids.as_mut_ptr() as *mut libc::c_void,
                cap,
            )
        };
        if bytes <= 0 {
            return Vec::new();
        }
        pids.truncate((bytes as usize) / std::mem::size_of::<i32>());
        pids.retain(|&p| p > 0);
        pids.sort_unstable();
        pids
    }

    /// The parent of `pid`, None when it cannot be read.
    pub(crate) fn read_proc_ppid(pid: i32) -> Option<i32> {
        if pid <= 0 {
            return None;
        }
        let mut info: libc::proc_bsdinfo = unsafe { std::mem::zeroed() };
        let size = std::mem::size_of::<libc::proc_bsdinfo>() as libc::c_int;
        let ret = unsafe {
            proc_pidinfo(pid, libc::PROC_PIDTBSDINFO, 0, &mut info as *mut libc::proc_bsdinfo as *mut libc::c_void, size)
        };
        (ret == size).then_some(info.pbi_ppid as i32)
    }

    fn read_start_time(pid: i32) -> Option<f64> {
        if pid <= 0 {
            return None;
        }
        let mut info: libc::proc_bsdinfo = unsafe { std::mem::zeroed() };
        let size = std::mem::size_of::<libc::proc_bsdinfo>() as libc::c_int;
        let ret = unsafe {
            proc_pidinfo(
                pid,
                libc::PROC_PIDTBSDINFO,
                0,
                &mut info as *mut libc::proc_bsdinfo as *mut libc::c_void,
                size,
            )
        };
        if ret != size || info.pbi_start_tvsec == 0 {
            return None;
        }
        Some(info.pbi_start_tvsec as f64 + info.pbi_start_tvusec as f64 / 1_000_000.0)
    }

    pub(crate) fn cwd_and_start_time(pid: i32, pgrp: i32) -> (Option<String>, Option<f64>) {
        let mut cwd = read_proc_cwd(pid);
        let mut start = read_start_time(pid);
        if cwd.is_none() || start.is_none() {
            for member in pgrp_members(pgrp) {
                if member == pid {
                    continue;
                }
                if cwd.is_none() {
                    cwd = read_proc_cwd(member);
                }
                if start.is_none() {
                    start = read_start_time(member);
                }
                if cwd.is_some() && start.is_some() {
                    break;
                }
            }
        }
        (cwd, start)
    }

    pub fn read_proc_argv(pid: i32) -> Vec<String> {
        read_procargs2(pid).map(|buf| parse_procargs2(&buf)).unwrap_or_default()
    }

    /// Process `pid`'s `KERN_PROCARGS2`: its executable path, arguments and environment.
    pub(crate) fn read_procargs2(pid: i32) -> Option<Vec<u8>> {
        if pid <= 0 {
            return None;
        }
        let mut argmax: libc::c_int = 0;
        let mut size = std::mem::size_of::<libc::c_int>();
        let mut mib = [libc::CTL_KERN, libc::KERN_ARGMAX];
        let ok = unsafe {
            libc::sysctl(
                mib.as_mut_ptr(),
                2,
                &mut argmax as *mut libc::c_int as *mut libc::c_void,
                &mut size,
                std::ptr::null_mut(),
                0,
            )
        };
        if ok != 0 || argmax <= 0 {
            return None;
        }
        let mut buf = vec![0u8; argmax as usize];
        let mut size = buf.len();
        let mut mib = [libc::CTL_KERN, libc::KERN_PROCARGS2, pid];
        let ok = unsafe {
            libc::sysctl(
                mib.as_mut_ptr(),
                3,
                buf.as_mut_ptr() as *mut libc::c_void,
                &mut size,
                std::ptr::null_mut(),
                0,
            )
        };
        if ok != 0 {
            return None;
        }
        buf.truncate(size);
        Some(buf)
    }

    pub fn inspect_process(master_fd: Option<i32>, child_pid: i32) -> ProcessSnapshot {
        let fg_group = master_fd
            .map(|fd| unsafe { libc::tcgetpgrp(fd) })
            .filter(|&g| g > 0)
            .unwrap_or(child_pid);

        let mut fg_pid = fg_group;
        let mut name = read_proc_name(fg_pid);
        let mut cwd = read_proc_cwd(fg_pid);

        if cwd.is_none() && fg_group > 0 {
            for member in pgrp_members(fg_group) {
                if let Some(member_cwd) = read_proc_cwd(member) {
                    fg_pid = member;
                    name = read_proc_name(member);
                    cwd = Some(member_cwd);
                    break;
                }
            }
        }

        if name.is_empty() && child_pid > 0 {
            name = read_proc_name(child_pid);
        }
        // A leader that only launched what runs (`launched_member`): name that member, so an
        // agent started through a shell function, a script or `sudo` is recognised. Also when
        // the leader is gone and the member taken for it is such a shell, still waiting.
        if is_known_shell(&name) || is_forking_launcher(&name) {
            let members: Vec<GroupMember> = pgrp_members(fg_group)
                .into_iter()
                .filter(|&p| p != fg_pid)
                .filter_map(|p| Some((p, read_proc_ppid(p)?, read_proc_name(p))))
                .collect();
            let leader = fg_pid;
            if let Some(member) = launched_member(leader, &name, &members, || is_interactive_shell_argv(&name, &read_proc_argv(leader))) {
                fg_pid = member;
                name = read_proc_name(member);
                if let Some(member_cwd) = read_proc_cwd(member) {
                    cwd = Some(member_cwd);
                }
            }
        }
        let _ = CStr::from_bytes_with_nul;
        let interactive_shell = is_known_shell(&name);
        ProcessSnapshot {
            pid: child_pid,
            foreground_pid: fg_pid,
            foreground_group: fg_group,
            program_name: name,
            cwd: cwd.unwrap_or_default(),
            interactive_shell,
            raw_input: foreground_reads_raw_input(master_fd, fg_group),
        }
    }

    pub fn locate_agent_session(
        program_name: &str,
        pid: i32,
        pgrp: i32,
    ) -> Option<AgentSessionHint> {
        let mut candidate_pids = Vec::new();
        if pid > 0 {
            candidate_pids.push(pid);
        }
        for member in pgrp_members(pgrp) {
            if !candidate_pids.contains(&member) {
                candidate_pids.push(member);
            }
        }

        for p in candidate_pids {
            let paths = read_proc_open_paths(p);
            if let Some(hint) = extract_agent_hint_from_paths(program_name, &paths) {
                return Some(hint);
            }
        }
        None
    }
}

#[cfg(target_os = "linux")]
mod linux {
    use super::*;
    use std::fs;
    use std::path::Path;

    /// The parent of `pid`, None when it cannot be read.
    fn read_proc_ppid(pid: i32) -> Option<i32> {
        super::parse_proc_stat_ppid(&fs::read_to_string(format!("/proc/{pid}/stat")).ok()?)
    }

    fn read_proc_name(pid: i32) -> String {
        // `/proc/<pid>/cmdline` preserves full names longer than Linux's 15-byte `comm` limit
        if let Ok(bytes) = fs::read(format!("/proc/{pid}/cmdline")) {
            if let Some(first) = bytes.split(|&b| b == 0).next() {
                let raw = String::from_utf8_lossy(first);
                let trimmed = raw.trim().trim_start_matches('-');
                if let Some(base) = Path::new(trimmed).file_name().and_then(|s| s.to_str()) {
                    if !base.is_empty() {
                        return base.to_string();
                    }
                }
            }
        }
        fs::read_to_string(format!("/proc/{pid}/comm"))
            .unwrap_or_default()
            .trim()
            .to_string()
    }

    pub fn read_proc_argv(pid: i32) -> Vec<String> {
        if pid <= 0 {
            return Vec::new();
        }
        match fs::read(format!("/proc/{pid}/cmdline")) {
            Ok(bytes) => split_nul_args(&bytes, MAX_ARGV)
                .into_iter()
                .filter(|a| !a.is_empty())
                .collect(),
            Err(_) => Vec::new(),
        }
    }

    pub(crate) fn pgrp_members(pgrp: i32) -> Vec<i32> {
        let mut members = Vec::new();
        if pgrp <= 0 {
            return members;
        }
        let Ok(entries) = fs::read_dir("/proc") else {
            return members;
        };
        for entry in entries.flatten() {
            let Some(name) = entry.file_name().to_str().map(String::from) else {
                continue;
            };
            let Ok(pid) = name.parse::<i32>() else {
                continue;
            };
            if let Ok(stat) = fs::read_to_string(format!("/proc/{pid}/stat")) {
                if parse_proc_stat_pgrp(&stat) == Some(pgrp) {
                    members.push(pid);
                }
            }
        }
        members.sort_unstable();
        members
    }

    /// Seconds since the Unix epoch the process started: `/proc/<pid>/stat` field 22 (clock
    /// ticks after boot) plus `/proc/stat`'s `btime`.
    fn read_start_time(pid: i32) -> Option<f64> {
        if pid <= 0 {
            return None;
        }
        let stat = fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
        let ticks = parse_proc_stat_start_ticks(&stat)?;
        let boot = fs::read_to_string("/proc/stat").ok()?;
        let btime = boot
            .lines()
            .find_map(|l| l.strip_prefix("btime "))
            .and_then(|v| v.trim().parse::<f64>().ok())?;
        let hz = unsafe { libc::sysconf(libc::_SC_CLK_TCK) };
        if hz <= 0 {
            return None;
        }
        Some(btime + ticks as f64 / hz as f64)
    }

    pub(crate) fn cwd_and_start_time(pid: i32, pgrp: i32) -> (Option<String>, Option<f64>) {
        let cwd_of = |p: i32| {
            fs::read_link(format!("/proc/{p}/cwd"))
                .ok()
                .map(|p| p.to_string_lossy().into_owned())
        };
        let mut cwd = if pid > 0 { cwd_of(pid) } else { None };
        let mut start = read_start_time(pid);
        if cwd.is_none() || start.is_none() {
            for member in pgrp_members(pgrp) {
                if member == pid {
                    continue;
                }
                if cwd.is_none() {
                    cwd = cwd_of(member);
                }
                if start.is_none() {
                    start = read_start_time(member);
                }
                if cwd.is_some() && start.is_some() {
                    break;
                }
            }
        }
        (cwd, start)
    }

    pub(crate) fn read_proc_open_paths(pid: i32) -> Vec<(i32, String)> {
        let mut out = Vec::new();
        let Ok(entries) = fs::read_dir(format!("/proc/{pid}/fd")) else {
            return out;
        };
        for entry in entries.flatten() {
            let fd = entry
                .file_name()
                .to_str()
                .and_then(|s| s.parse::<i32>().ok())
                .unwrap_or(-1);
            if let Ok(target) = fs::read_link(entry.path()) {
                out.push((fd, target.to_string_lossy().into_owned()));
            }
        }
        out
    }

    pub fn inspect_process(master_fd: Option<i32>, child_pid: i32) -> ProcessSnapshot {
        let fg_group = master_fd
            .map(|fd| unsafe { libc::tcgetpgrp(fd) })
            .filter(|&g| g > 0)
            .unwrap_or(child_pid);
        let members = pgrp_members(fg_group);
        // As on macOS: the group's leader names it, and a leader that only launched what runs (a
        // shell running a command or script, `sudo`, …) names that program (`launched_member`).
        // A gone leader (its job lives on): the oldest member that is no shell.
        let mut fg_pid = if members.contains(&fg_group) {
            fg_group
        } else {
            members
                .iter()
                .copied()
                .find(|&p| {
                    let n = read_proc_name(p);
                    !n.is_empty() && !is_known_shell(&n)
                })
                .or_else(|| members.first().copied())
                .unwrap_or(fg_group)
        };
        let mut name = read_proc_name(fg_pid);
        if fg_pid == fg_group && (is_known_shell(&name) || is_forking_launcher(&name)) {
            let group: Vec<GroupMember> = members
                .iter()
                .copied()
                .filter(|&p| p != fg_pid)
                .filter_map(|p| Some((p, read_proc_ppid(p)?, read_proc_name(p))))
                .collect();
            let leader = fg_pid;
            if let Some(member) = launched_member(leader, &name, &group, || is_interactive_shell_argv(&name, &read_proc_argv(leader))) {
                fg_pid = member;
                name = read_proc_name(member);
            }
        }
        let cwd = fs::read_link(format!("/proc/{fg_pid}/cwd"))
            .or_else(|_| fs::read_link(format!("/proc/{child_pid}/cwd")))
            .map(|p| p.to_string_lossy().into_owned())
            .unwrap_or_default();
        let interactive_shell = is_known_shell(&name);
        ProcessSnapshot {
            pid: child_pid,
            foreground_pid: fg_pid,
            foreground_group: fg_group,
            program_name: name,
            cwd,
            interactive_shell,
            raw_input: foreground_reads_raw_input(master_fd, fg_group),
        }
    }

    pub fn locate_agent_session(
        program_name: &str,
        pid: i32,
        pgrp: i32,
    ) -> Option<AgentSessionHint> {
        let mut candidate_pids = Vec::new();
        if pid > 0 {
            candidate_pids.push(pid);
        }
        for member in pgrp_members(pgrp) {
            if !candidate_pids.contains(&member) {
                candidate_pids.push(member);
            }
        }
        for p in candidate_pids {
            let paths = read_proc_open_paths(p);
            if let Some(hint) = extract_agent_hint_from_paths(program_name, &paths) {
                return Some(hint);
            }
        }
        None
    }
}

#[cfg(target_os = "windows")]
mod windows {
    use super::*;
    use std::collections::{HashMap, VecDeque};
    use std::ffi::c_void;
    use std::sync::OnceLock;

    const TH32CS_SNAPPROCESS: u32 = 0x00000002;
    const INVALID_HANDLE_VALUE: isize = -1;
    const MAX_PATH: usize = 260;
    const PROCESS_QUERY_INFORMATION: u32 = 0x0400;
    const PROCESS_VM_READ: u32 = 0x0010;

    #[repr(C)]
    struct ProcessEntry32W {
        dw_size: u32,
        cnt_usage: u32,
        th32_process_id: u32,
        th32_default_heap_id: usize,
        th32_module_id: u32,
        cnt_threads: u32,
        th32_parent_process_id: u32,
        pc_pri_class_base: i32,
        dw_flags: u32,
        sz_exe_file: [u16; MAX_PATH],
    }

    #[repr(C)]
    struct ProcessBasicInformation {
        exit_status: i32,
        peb_base_address: usize,
        affinity_mask: usize,
        base_priority: isize,
        unique_process_id: usize,
        inherited_from_unique_process_id: usize,
    }

    #[repr(C)]
    struct UnicodeString {
        length: u16,
        maximum_length: u16,
        buffer: usize,
    }

    #[repr(C)]
    struct RtlUserProcessParametersCurDir {
        allocation_size: u32,
        size: u32,
        flags: u32,
        debug_flags: u32,
        console_handle: usize,
        console_flags: u32,
        h_std_input: usize,
        h_std_output: usize,
        h_std_error: usize,
        current_directory_dos_path: UnicodeString,
    }

    type NtQueryInformationProcessFn = unsafe extern "system" fn(
        process_handle: isize,
        process_information_class: u32,
        process_information: *mut c_void,
        process_information_length: u32,
        return_length: *mut u32,
    ) -> i32;

    #[link(name = "kernel32")]
    extern "system" {
        fn CreateToolhelp32Snapshot(dw_flags: u32, th32_process_id: u32) -> isize;
        fn Process32FirstW(h_snapshot: isize, lppe: *mut ProcessEntry32W) -> i32;
        fn Process32NextW(h_snapshot: isize, lppe: *mut ProcessEntry32W) -> i32;
        fn OpenProcess(dw_desired_access: u32, b_inherit_handle: i32, dw_process_id: u32) -> isize;
        fn ReadProcessMemory(
            h_process: isize,
            lp_base_address: *const c_void,
            lp_buffer: *mut c_void,
            n_size: usize,
            lp_number_of_bytes_read: *mut usize,
        ) -> i32;
        fn GetModuleHandleA(lp_module_name: *const u8) -> isize;
        fn GetProcAddress(h_module: isize, lp_proc_name: *const u8) -> *const c_void;
        fn CloseHandle(h_object: isize) -> i32;
    }

    fn nt_query_information_process() -> Option<NtQueryInformationProcessFn> {
        static FN: OnceLock<Option<NtQueryInformationProcessFn>> = OnceLock::new();
        *FN.get_or_init(|| unsafe {
            let ntdll = GetModuleHandleA(b"ntdll.dll\0".as_ptr());
            if ntdll == 0 {
                return None;
            }
            let proc = GetProcAddress(ntdll, b"NtQueryInformationProcess\0".as_ptr());
            if proc.is_null() {
                None
            } else {
                Some(std::mem::transmute::<*const c_void, NtQueryInformationProcessFn>(proc))
            }
        })
    }

    unsafe fn read_remote_value<T>(process: isize, addr: usize) -> Option<T> {
        if addr == 0 {
            return None;
        }
        let mut out = std::mem::MaybeUninit::<T>::uninit();
        let mut read = 0usize;
        let ok = ReadProcessMemory(
            process,
            addr as *const c_void,
            out.as_mut_ptr() as *mut c_void,
            std::mem::size_of::<T>(),
            &mut read,
        );
        if ok != 0 && read == std::mem::size_of::<T>() {
            Some(out.assume_init())
        } else {
            None
        }
    }

    fn normalize_windows_cwd(raw: String) -> String {
        let trimmed = raw
            .strip_prefix(r"\\?\UNC\")
            .map(|rest| format!(r"\\{rest}"))
            .or_else(|| raw.strip_prefix(r"\\?\").map(String::from))
            .unwrap_or(raw);
        if trimmed.len() > 3 && trimmed.ends_with('\\') {
            trimmed.trim_end_matches('\\').to_string()
        } else {
            trimmed
        }
    }

    fn read_proc_cwd(pid: u32) -> Option<String> {
        if pid == 0 {
            return None;
        }
        let query = nt_query_information_process()?;
        let handle = unsafe { OpenProcess(PROCESS_QUERY_INFORMATION | PROCESS_VM_READ, 0, pid) };
        if handle == 0 || handle == INVALID_HANDLE_VALUE {
            return None;
        }
        let result = (|| {
            let mut pbi = std::mem::MaybeUninit::<ProcessBasicInformation>::zeroed();
            let mut ret_len = 0u32;
            let status = unsafe {
                query(
                    handle,
                    0,
                    pbi.as_mut_ptr() as *mut c_void,
                    std::mem::size_of::<ProcessBasicInformation>() as u32,
                    &mut ret_len,
                )
            };
            if status < 0 {
                return None;
            }
            let pbi = unsafe { pbi.assume_init() };
            if pbi.peb_base_address == 0 {
                return None;
            }
            #[cfg(target_pointer_width = "64")]
            const PROCESS_PARAMETERS_OFFSET: usize = 0x20;
            #[cfg(target_pointer_width = "32")]
            const PROCESS_PARAMETERS_OFFSET: usize = 0x10;

            let proc_params: usize =
                unsafe { read_remote_value(handle, pbi.peb_base_address + PROCESS_PARAMETERS_OFFSET) }?;
            let dos_path_offset =
                std::mem::offset_of!(RtlUserProcessParametersCurDir, current_directory_dos_path);
            let cur_dir: UnicodeString =
                unsafe { read_remote_value(handle, proc_params + dos_path_offset) }?;
            let byte_len = cur_dir.length as usize;
            if byte_len == 0 || byte_len > 4096 || byte_len % 2 != 0 || cur_dir.buffer == 0 {
                return None;
            }
            let mut wide = vec![0u16; byte_len / 2];
            let mut read = 0usize;
            let ok = unsafe {
                ReadProcessMemory(
                    handle,
                    cur_dir.buffer as *const c_void,
                    wide.as_mut_ptr() as *mut c_void,
                    byte_len,
                    &mut read,
                )
            };
            if ok == 0 || read != byte_len {
                return None;
            }
            let decoded = normalize_windows_cwd(String::from_utf16_lossy(&wide));
            if decoded.is_empty() {
                None
            } else {
                Some(decoded)
            }
        })();
        unsafe {
            CloseHandle(handle);
        }
        result
    }

    fn snapshot_processes() -> HashMap<u32, (u32, String)> {
        let mut map = HashMap::new();
        let handle = unsafe { CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0) };
        if handle == INVALID_HANDLE_VALUE || handle == 0 {
            return map;
        }
        let mut entry = ProcessEntry32W {
            dw_size: std::mem::size_of::<ProcessEntry32W>() as u32,
            cnt_usage: 0,
            th32_process_id: 0,
            th32_default_heap_id: 0,
            th32_module_id: 0,
            cnt_threads: 0,
            th32_parent_process_id: 0,
            pc_pri_class_base: 0,
            dw_flags: 0,
            sz_exe_file: [0; MAX_PATH],
        };
        let mut ok = unsafe { Process32FirstW(handle, &mut entry) };
        while ok != 0 {
            let nul = entry
                .sz_exe_file
                .iter()
                .position(|&c| c == 0)
                .unwrap_or(MAX_PATH);
            let name = String::from_utf16_lossy(&entry.sz_exe_file[..nul]);
            map.insert(entry.th32_process_id, (entry.th32_parent_process_id, name));
            ok = unsafe { Process32NextW(handle, &mut entry) };
        }
        unsafe {
            CloseHandle(handle);
        }
        map
    }

    pub(crate) fn cwd_of(pid: i32) -> Option<String> {
        if pid <= 0 {
            return None;
        }
        read_proc_cwd(pid as u32)
    }

    const PROCESS_QUERY_LIMITED_INFORMATION: u32 = 0x1000;

    pub(crate) fn is_alive(pid: u32) -> bool {
        let handle = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) };
        if handle == 0 || handle == INVALID_HANDLE_VALUE {
            return false;
        }
        unsafe {
            CloseHandle(handle);
        }
        true
    }

    // ConPTY has no Unix foreground process group. Walk through shells
    // and launchers, but stop each branch at the interactive agent. Its
    // Git, ripgrep and shell children don't own the terminal title, cwd or
    // input. Retain the deepest non-shell rule for ordinary CLI commands.
    fn foreground_pid(root: u32, procs: &HashMap<u32, (u32, String)>) -> u32 {
        let mut children: HashMap<u32, Vec<u32>> = HashMap::new();
        for (&pid, (parent, _)) in procs {
            if pid != root && pid != *parent {
                children.entry(*parent).or_default().push(pid);
            }
        }
        let mut queue = VecDeque::from([(root, 0usize)]);
        let mut best = (false, 0, false, root);
        for _ in 0..256 {
            let Some((pid, depth)) = queue.pop_front() else { break };
            if let Some((_, name)) = procs.get(&pid) {
                if !name.eq_ignore_ascii_case("conhost.exe") {
                    let agent = is_coding_agent_program(name);
                    // Resolve ties consistently across randomized map iterations.
                    let command = agent || (pid != root && !is_known_shell(name));
                    best = best.max((command, depth, agent, pid));
                    if agent {
                        continue;
                    }
                }
            }
            if let Some(kids) = children.get(&pid) {
                queue.extend(kids.iter().map(|&child| (child, depth + 1)));
            }
        }
        best.3
    }

    pub fn inspect_process(child_pid: i32) -> ProcessSnapshot {
        if child_pid <= 0 {
            return ProcessSnapshot::default();
        }
        let root = child_pid as u32;
        let procs = snapshot_processes();
        let fg_pid = foreground_pid(root, &procs);
        let raw_name = procs
            .get(&fg_pid)
            .map(|(_, n)| n.clone())
            .unwrap_or_default();
        let program_name = raw_name
            .strip_suffix(".exe")
            .or_else(|| raw_name.strip_suffix(".EXE"))
            .unwrap_or(&raw_name)
            .to_string();
        let interactive_shell = is_known_shell(&raw_name);
        let cwd = read_proc_cwd(fg_pid)
            .or_else(|| read_proc_cwd(root))
            .unwrap_or_default();
        ProcessSnapshot {
            pid: child_pid,
            foreground_pid: fg_pid as i32,
            foreground_group: fg_pid as i32,
            program_name,
            cwd,
            interactive_shell,
            raw_input: None,
        }
    }

    #[cfg(test)]
    mod tests {
        use super::*;

        fn owner(rows: &[(u32, u32, &str)]) -> u32 {
            let processes = rows.iter().map(|&(pid, parent, name)| {
                (pid, (parent, name.to_owned()))
            }).collect();
            foreground_pid(1, &processes)
        }

        #[test]
        fn agent_keeps_ownership_across_git_polls_and_nested_shells() {
            for name in ["codex.exe", "Claude.EXE", "cursor-agent.exe", "traex", "gemini.exe"] {
                let mut tree = vec![(1, 0, "pwsh.exe"), (2, 1, "node.exe"), (3, 2, name)];
                assert_eq!(owner(&tree), 3);
                tree.extend([(4, 3, "git.exe"), (5, 3, "cmd.exe"), (6, 5, "rg.exe")]);
                assert_eq!(owner(&tree), 3);
                tree.truncate(1);
                assert_eq!(owner(&tree), 1);
            }
        }

        #[test]
        fn direct_agent_root_and_unrelated_shell_command_are_distinct() {
            assert_eq!(owner(&[(1, 0, "CODEX.EXE"), (2, 1, "git.exe")]), 1);
            assert_eq!(owner(&[(1, 0, "cmd.exe"), (2, 1, "git.exe")]), 2);
            assert_eq!(owner(&[(1, 0, "pwsh.exe"), (2, 1, "conhost.exe")]), 1);
            assert_eq!(owner(&[(1, 0, "pwsh.exe"), (2, 1, "codex helper.exe"),
                (3, 2, "git.exe")]), 3);
        }

        #[test]
        fn repeated_snapshots_ignore_orphans_and_choose_stable_siblings() {
            let rows = [(1, 9, "pwsh.exe"), (9, 1, "cmd.exe"), (3, 9, "node.exe"),
                        (4, 9, "git.exe"), (6, 77, "codex.exe")];
            for _ in 0..16 {
                assert_eq!(owner(&rows), 4);
            }
            assert_eq!(owner(&[]), 1);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_procargs2() {
        // argc 3, the exec path, padding, then argv, then the environment.
        let mut buf = 3i32.to_ne_bytes().to_vec();
        buf.extend_from_slice(b"/Users/u/.local/share/cursor-agent/versions/1/node\0\0\0\0");
        buf.extend_from_slice(b"/Users/u/.local/bin/agent\0--use-system-ca\0/Users/u/.local/share/cursor-agent/versions/1/index.js\0HOME=/Users/u\0");
        assert_eq!(
            parse_procargs2(&buf),
            vec![
                "/Users/u/.local/bin/agent".to_string(),
                "--use-system-ca".to_string(),
                "/Users/u/.local/share/cursor-agent/versions/1/index.js".to_string(),
            ]
        );
        assert!(parse_procargs2(&[1, 0]).is_empty());
        assert!(parse_procargs2(&3i32.to_ne_bytes()).is_empty());
    }

    /// The pid of a program just started. Linux gives control back to whoever started it a moment
    /// before its arguments and environment can be read.
    #[cfg(unix)]
    fn started(child: &std::process::Child) -> i32 {
        let pid = child.id() as i32;
        #[cfg(target_os = "linux")]
        for _ in 0..1000 {
            let readable = |file: &str| std::fs::read(format!("/proc/{pid}/{file}")).is_ok_and(|bytes| !bytes.is_empty());
            if readable("cmdline") && readable("environ") {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(2));
        }
        pid
    }

    #[cfg(unix)]
    #[test]
    fn reads_a_live_processes_argv() {
        let mut child = std::process::Command::new("/bin/sleep")
            .arg("7")
            .spawn()
            .unwrap();
        let argv = read_process_argv(started(&child));
        let _ = child.kill();
        let _ = child.wait();
        if cfg!(any(target_os = "macos", target_os = "linux")) {
            assert_eq!(argv, vec!["/bin/sleep".to_string(), "7".to_string()]);
        }
        assert!(read_process_argv(-1).is_empty());
    }

    /// Whole, however many there are and however long.
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[test]
    fn reads_every_argument_of_a_live_process() {
        let long = "x".repeat(3 * MAX_ARG_LEN);
        let mut args = vec!["-c", "sleep 7; :", "sh", "", "two words"];
        args.extend(std::iter::repeat_n("more", 2 * MAX_ARGV));
        args.push(&long);
        let mut child = std::process::Command::new("/bin/sh").args(&args).spawn().unwrap();
        let read = read_process_args(started(&child));
        let _ = child.kill();
        let _ = child.wait();
        assert_eq!(read, Some(std::iter::once("/bin/sh").chain(args).map(String::from).collect()));
        assert_eq!(read_process_args(-1), None);
    }

    #[test]
    fn parses_the_environment_after_procargs2s_arguments() {
        let mut buf = 2i32.to_ne_bytes().to_vec();
        buf.extend_from_slice(b"/opt/claude/versions/2.1.339\0\0\0\0");
        buf.extend_from_slice(b"claude\0CLAUDE_CONFIG_DIR=/not/this/one\0");
        buf.extend_from_slice(b"HOME=/Users/u\0CLAUDE_CONFIG_DIR_X=no\0CLAUDE_CONFIG_DIR=/Users/u/.claude-work\0CLAUDE_CONFIG_DIR=later\0\0\0");
        buf.extend_from_slice(b"executable_path=/opt/claude/versions/2.1.339\0");
        assert_eq!(
            procargs2_env_var(&buf, "CLAUDE_CONFIG_DIR"),
            Some(Some("/Users/u/.claude-work".to_string())),
            "an argument that looks like an assignment is not the environment; the first entry wins"
        );
        assert_eq!(procargs2_env_var(&buf, "CODEX_HOME"), Some(None));
        assert_eq!(procargs2_env_var(&buf, "executable_path"), Some(None), "nothing after the environment");
        assert_eq!(procargs2_env_var(&3i32.to_ne_bytes(), "HOME"), None);
        // An Apple platform binary: nothing after its arguments, so its environment is unknown.
        let mut withheld = 2i32.to_ne_bytes().to_vec();
        withheld.extend_from_slice(b"/bin/zsh\0\0\0\0-zsh\0-l\0");
        assert_eq!(procargs2_env_var(&withheld, "CLAUDE_CONFIG_DIR"), None);
        let entries: [&[u8]; 3] = [b"A=1", b"EMPTY=", b"B"];
        assert_eq!(env_var_in(entries.into_iter(), "EMPTY"), Some(String::new()));
        assert_eq!(env_var_in(entries.into_iter(), "B"), None);
    }

    /// The environment a process was started with, read back from the kernel: a variable set
    /// for that process alone (as `CLAUDE_CONFIG_DIR=… claude` or a wrapper sets it).
    /// The child is this test binary (macOS withholds the environment of Apple's own binaries,
    /// such as `/bin/sleep`, but not of a program like Claude Code).
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[test]
    fn reads_a_variable_from_a_live_processes_environment() {
        let mut child = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "process::tests::env_probe_child", "--ignored", "--test-threads=1", "-q"])
            .env("FUGUE_ENV_PROBE_CHILD", "1")
            .env("CLAUDE_CONFIG_DIR", "/tmp/fugue-claude config")
            .env_remove("CODEX_HOME")
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn()
            .unwrap();
        let pid = started(&child);
        let set = read_process_env_var(pid, "CLAUDE_CONFIG_DIR");
        let unset = read_process_env_var(pid, "CODEX_HOME");
        let _ = child.kill();
        let _ = child.wait();
        assert_eq!(set, Some(Some("/tmp/fugue-claude config".to_string())));
        assert_eq!(unset, Some(None));
        assert_eq!(read_process_env_var(-1, "CLAUDE_CONFIG_DIR"), None);
        assert!(job_pids(-1, -1).is_empty());
        assert_eq!(job_pids(pid, pid), vec![pid]);
    }

    /// Not a test of its own: the process `reads_a_variable_from_a_live_processes_environment`
    /// starts, alive for as long as that test reads it.
    #[test]
    #[ignore]
    fn env_probe_child() {
        if std::env::var_os("FUGUE_ENV_PROBE_CHILD").is_some() {
            std::thread::sleep(std::time::Duration::from_secs(10));
        }
    }

    /// Cursor's CLI under its launcher runs as `node` (argv[0] `agent`): its chat store is found
    /// as for `cursor-agent`, but only in Cursor's own data directory.
    #[test]
    fn finds_cursors_chat_store_under_node_or_agent() {
        let chat = "/Users/u/.cursor/chats/0a1b/47919ce0-c42d-4b01-9e1e-9bc7002f36f4";
        let paths = vec![
            (12, format!("{chat}/store.db")),
            (13, format!("{chat}/store.db-wal")),
        ];
        for name in ["cursor-agent", "node", "agent"] {
            let hint =
                extract_agent_hint_from_paths(name, &paths).unwrap_or_else(|| panic!("{name}"));
            assert_eq!(hint.agent, "cursor");
            assert_eq!(hint.session_id, "47919ce0-c42d-4b01-9e1e-9bc7002f36f4");
        }
        let other = vec![(5, "/srv/app/chats/x/y/store.db".to_string())];
        assert!(extract_agent_hint_from_paths("node", &other).is_none());
        assert!(extract_agent_hint_from_paths("vite", &paths).is_none());
    }

    #[test]
    fn parses_linux_proc_stat_start_ticks() {
        let line = "4242 (node (x) y) S 1 4242 4242 0 -1 4194304 100 0 0 0 5 3 0 0 20 0 7 0 987654 1000 200";
        assert_eq!(parse_proc_stat_start_ticks(line), Some(987654));
        assert_eq!(parse_proc_stat_start_ticks("garbage"), None);
    }

    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[test]
    fn reads_this_processes_open_files_cwd_and_start_time() {
        let dir = std::env::temp_dir().join(format!("fugue-pty-open-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("thread.lock");
        let _file = std::fs::File::create(&path).unwrap();
        let me = std::process::id() as i32;
        let canonical = std::fs::canonicalize(&path).unwrap();
        let paths = open_paths_of_group(me, 0);
        assert!(
            paths.iter().any(|p| std::path::Path::new(p) == canonical || p.ends_with("thread.lock")),
            "{paths:?}"
        );
        let (cwd, start) = process_cwd_and_start_time(me, 0);
        assert!(cwd.is_some_and(|c| !c.is_empty()));
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_secs_f64();
        let start = start.expect("start time");
        assert!(start > now - 3600.0 * 24.0 && start <= now + 1.0, "{start} vs {now}");
        assert!(process_is_alive(me));
        assert!(!process_is_alive(0));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn parses_linux_proc_stat_ppid_with_spaces_and_parens() {
        assert_eq!(parse_proc_stat_ppid("4321 (my (weird) prog) S 1200 4321 4321 0 -1"), Some(1200));
        assert_eq!(parse_proc_stat_ppid("garbage"), None);
    }

    #[test]
    fn parses_linux_proc_stat_pgrp_with_spaces_and_parens() {
        let line = "12345 (my (weird) proc) S 100 54321 100 0 -1 4194304";
        assert_eq!(parse_proc_stat_pgrp(line), Some(54321));
    }

    #[test]
    fn recognizes_unix_and_windows_shells() {
        assert!(is_known_shell("zsh"));
        assert!(is_known_shell("-zsh"));
        assert!(is_known_shell("bash"));
        assert!(is_known_shell("pwsh.exe"));
        assert!(is_known_shell("PowerShell.EXE"));
        assert!(is_known_shell(r"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"));
        assert!(is_known_shell("cmd.exe"));
        assert!(!is_known_shell("claude"));
        assert!(!is_known_shell("codex.exe"));
        assert!(is_powershell("pwsh"));
        assert!(is_powershell("pwsh.exe"));
        assert!(is_powershell("PowerShell.EXE"));
        assert!(!is_powershell("cmd.exe"));
        assert!(!is_powershell("bash"));
    }

    #[test]
    fn extracts_agent_hints_across_unix_and_windows_separators() {
        let paths = vec![
            (3, r"C:\Users\dev\.gemini\antigravity-cli\presence\abc-123.lock".to_string()),
        ];
        let hint = extract_agent_hint_from_paths("agy.exe", &paths).unwrap();
        assert_eq!(hint.agent, "agy");
        assert_eq!(hint.session_id, "abc-123");

        let codex_paths = vec![(
            5,
            "/home/dev/.codex/thread-writer-locks/12345678-1234-1234-1234-1234567890ab.lock"
                .to_string(),
        )];
        let chint = extract_agent_hint_from_paths("codex", &codex_paths).unwrap();
        assert_eq!(chint.agent, "codex");
        assert_eq!(chint.session_id, "12345678-1234-1234-1234-1234567890ab");

        let cursor_agent_paths = vec![(
            9,
            "/Users/dev/.cursor/chats/abc123/chat-uuid-42/store.db-wal".to_string(),
        )];
        let cur_hint = extract_agent_hint_from_paths("agent", &cursor_agent_paths).unwrap();
        assert_eq!(cur_hint.agent, "cursor");
        assert_eq!(cur_hint.session_id, "chat-uuid-42");
        assert!(cur_hint.data_dir.ends_with("/store.db"));
    }

    /// Runs `script` under `/bin/sh` in a pty and waits until it prints `READY`.
    #[cfg(unix)]
    fn pty_running(script: &str) -> crate::pty::PtyHandle {
        use std::io::Read;
        let mut handle = crate::pty::PtyHandle::spawn(crate::pty::SpawnRequest {
            shell: None,
            command: Some(vec!["/bin/sh".to_string(), "-c".to_string(), script.to_string()]),
            cwd: std::env::temp_dir(),
            cols: 80,
            rows: 24,
            cell_width: 9,
            cell_height: 20,
            env: std::collections::HashMap::new(),
            shell_integration_dir: None,
        })
        .unwrap();
        let mut seen = String::new();
        let mut buf = [0u8; 256];
        while !seen.contains("READY") {
            match handle.reader.read(&mut buf) {
                Ok(n) if n > 0 => seen.push_str(&String::from_utf8_lossy(&buf[..n])),
                _ => panic!("the script ended before READY: {seen:?}"),
            }
        }
        handle
    }

    /// A job whose leader only launched what runs (a shell running a command or a script, as a
    /// shell function's wrapper does around an agent) is named by the program it runs.
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[test]
    fn a_job_a_shell_launched_is_named_by_the_program_it_runs() {
        // Job control puts the inner shell's job in a foreground group of its own; the inner
        // shell (no job control) keeps `sleep` in that group and leads it, waiting.
        let mut handle = pty_running("set -m; /bin/sh -c 'sleep 30 & printf READY; wait'");
        let fd = handle.master_raw_fd().expect("a pty has a master fd");
        let mut info = inspect_process(Some(fd), handle.pid);
        for _ in 0..40 {
            if info.program_name == "sleep" {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(50));
            info = inspect_process(Some(fd), handle.pid);
        }
        assert_ne!(info.foreground_group, handle.pid, "the job runs in a group of its own");
        assert_eq!(info.program_name, "sleep");
        assert_ne!(info.foreground_pid, info.foreground_group, "the leader was only the launcher");
        assert!(!info.interactive_shell);
        let _ = handle.child.kill();
    }

    #[test]
    fn the_member_a_launcher_started_is_what_runs() {
        let m = |pid: i32, ppid: i32, name: &str| (pid, ppid, name.to_string());
        // A shell function's wrapper: `sh /usr/bin/command codex …` (leader 100).
        assert_eq!(launched_member(100, "sh", &[m(101, 100, "codex")], || false), Some(101));
        assert_eq!(launched_member(100, "sudo", &[m(101, 100, "codex")], || unreachable!()), Some(101));
        // Through nested shells and launchers to the first real program.
        let nested = [m(101, 100, "bash"), m(102, 101, "caffeinate"), m(103, 102, "claude")];
        assert_eq!(launched_member(100, "sh", &nested, || false), Some(103));
        // The program's own children in the group (MCP servers, tools) are below it, newer or not.
        let mcp = [m(101, 100, "claude"), m(102, 101, "node"), m(103, 101, "python3"), m(104, 102, "npm")];
        assert_eq!(launched_member(100, "sh", &mcp, || false), Some(101));
        // A wrapper script's own later command is not the program either: the oldest child is.
        assert_eq!(launched_member(100, "sh", &[m(101, 100, "agy"), m(105, 100, "sleep")], || false), Some(101));
        // An interactive shell at its prompt keeps its name, whatever helpers share its group.
        assert_eq!(launched_member(100, "zsh", &[m(101, 100, "gitstatusd")], || true), None);
        // Nothing but shells, a member not below the leader, or a leader that runs itself.
        assert_eq!(launched_member(100, "sh", &[m(101, 100, "sh")], || false), None);
        assert_eq!(launched_member(100, "sh", &[m(101, 7, "codex")], || false), None);
        assert_eq!(launched_member(100, "codex", &[m(101, 100, "node")], || false), None);
        assert_eq!(launched_member(100, "sh", &[], || false), None);
    }

    /// The job's leader (a wrapper) has exited while a shell it started still waits for the
    /// program: the program is named, not that shell.
    #[cfg(target_os = "macos")]
    #[test]
    fn a_shell_left_waiting_after_its_leader_exited_is_looked_through() {
        // In a pipeline the first command leads the job's group; it exits at once and the job
        // goes on with the second, a shell waiting for perl.
        let script = "set -m; /bin/sh -c 'exit 0' | /bin/sh -c '/usr/bin/perl -e \"print q{READY}; \\$| = 1; sleep 30\"; true'";
        let mut handle = pty_running(script);
        let fd = handle.master_raw_fd().expect("a pty has a master fd");
        let mut info = inspect_process(Some(fd), handle.pid);
        for _ in 0..40 {
            if info.program_name == "perl" {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(50));
            info = inspect_process(Some(fd), handle.pid);
        }
        let _ = handle.child.kill();
        assert!(!process_is_alive(info.foreground_group), "the leader has exited");
        assert_eq!(info.program_name, "perl");
    }

    /// A wrapper script runs a program that starts helpers of its own in the same group, one that
    /// stays and others that come and go (as an agent's MCP servers and tools do): the program is
    /// named, at every look, never one of its helpers.
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[test]
    fn a_wrapped_programs_own_helpers_never_take_its_name() {
        let program = concat!(
            "if (!fork) { exec q{/bin/sleep}, q{30} } ",
            "print q{READY}; $| = 1; ",
            "for (1..200) { if (!fork) { exec q{/bin/sleep}, q{0.05} } wait_one(); select undef, undef, undef, 0.02 } ",
            "sub wait_one { waitpid(-1, 1) }"
        );
        let script = format!("set -m; /bin/sh -c '/usr/bin/perl -e \"{program}\"; true'");
        let mut handle = pty_running(&script);
        let fd = handle.master_raw_fd().expect("a pty has a master fd");
        let mut names = Vec::new();
        for _ in 0..30 {
            let info = inspect_process(Some(fd), handle.pid);
            assert_ne!(info.foreground_group, handle.pid, "the job runs in a group of its own");
            names.push(info.program_name);
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
        let _ = handle.child.kill();
        assert!(names.iter().all(|n| n == "perl"), "{names:?}");
    }

    /// The real terminal: a program that turns line buffering and echo off reads raw input; one
    /// that only prints, or only hides what is typed (a password prompt), does not.
    #[cfg(unix)]
    #[test]
    fn only_a_terminal_ui_reads_raw_input() {
        let foreground = |handle: &crate::pty::PtyHandle| {
            let fd = handle.master_raw_fd().expect("a pty has a master fd");
            (Some(fd), unsafe { libc::tcgetpgrp(fd) })
        };

        let mut ui = pty_running("stty -icanon -echo; printf READY; exec sleep 30");
        let (fd, group) = foreground(&ui);
        assert_eq!(foreground_reads_raw_input(fd, group), Some(true));
        assert_eq!(inspect_process(fd, ui.pid).raw_input, Some(true));
        // The mode is the terminal's: another group is not credited with it.
        assert_eq!(foreground_reads_raw_input(fd, 1), Some(false));
        assert_eq!(foreground_reads_raw_input(None, group), None);
        let _ = ui.child.kill();

        let mut plain = pty_running("printf READY; exec sleep 30");
        let (fd, group) = foreground(&plain);
        assert_eq!(foreground_reads_raw_input(fd, group), Some(false));
        assert_eq!(inspect_process(fd, plain.pid).raw_input, Some(false));
        let _ = plain.child.kill();

        let mut password = pty_running("stty -echo; printf READY; exec sleep 30");
        let (fd, group) = foreground(&password);
        assert_eq!(foreground_reads_raw_input(fd, group), Some(false));
        let _ = password.child.kill();
    }

    #[test]
    fn interactive_shell_argv_distinguishes_prompts_from_commands_and_scripts() {
        let s = |xs: &[&str]| xs.iter().map(|v| (*v).to_string()).collect::<Vec<_>>();
        assert!(is_interactive_shell_argv("zsh", &s(&["-zsh"])));
        assert!(is_interactive_shell_argv("zsh", &s(&["/bin/zsh", "-l"])));
        assert!(is_interactive_shell_argv("sh", &s(&["/bin/sh", "-i"])));
        assert!(is_interactive_shell_argv("bash", &s(&["/bin/bash", "--rcfile", "/tmp/rc"])));
        assert!(is_interactive_shell_argv("zsh", &[]));

        assert!(!is_interactive_shell_argv("sh", &s(&["/bin/sh", "-c", "while :; do echo hi; sleep 0.2; done"])));
        assert!(!is_interactive_shell_argv("zsh", &s(&["/bin/zsh", "-ic", "npm run dev"])));
        assert!(!is_interactive_shell_argv("bash", &s(&["/bin/bash", "./build.sh"])));
        assert!(!is_interactive_shell_argv("sh", &s(&["/bin/sh", "-s"])));
        assert!(!is_interactive_shell_argv("pwsh", &s(&["pwsh", "-Command", "Start-Sleep 60"])));
        assert!(!is_interactive_shell_argv("cmd", &s(&["cmd.exe", "/c", "ping -t localhost"])));
        assert!(!is_interactive_shell_argv("vim", &s(&["vim", "notes.md"])));
    }
}
