import Darwin
import Foundation

/// Starts this Mac's fugue-server for the Terminal app, Fugue Agents and the "Fugue Server" menu
/// bar helper, so that it
///
/// - outlives the app that started it (own session, stdin from `/dev/null`, output appended to
///   its log; nobody waits for it but a reaper thread while the app runs);
/// - is its own *responsible process* for macOS privacy permissions. A program normally inherits
///   its starter's responsibility, so Screen Recording, Accessibility and the rest asked for by
///   a program in a server-hosted terminal were the starter's: Fugue.app when the Terminal app
///   started the server, the helper or Deck otherwise, and lost on every ad-hoc reinstall of
///   that app. Spawned with responsibility disclaimed, the server answers for its terminals
///   itself, as "Fugue Server" (the binary runs from `Fugue Server.app/Contents/MacOS` and is
///   signed with that bundle's identifier, see `scripts/build.sh`).
///
/// Disclaiming uses `responsibility_spawnattrs_setdisclaim`, a libSystem export without a public
/// header (macOS 10.14+; LLDB, Chromium, Qt Creator and terminal emulators use it for the same
/// reason). The only public alternative is a launchd job, which would tie the server's lifetime,
/// environment and process group to launchd and need one registered job per state directory;
/// this keeps every existing behaviour. It is looked up at run time: without it the server is
/// still started, only responsibility stays with the starter.
public enum FugueServerSpawner {
    public struct SpawnError: Error, LocalizedError, Equatable {
        public let code: Int32
        public let executable: String
        public var errorDescription: String? {
            SL(format: "Could not start %@: %@", executable, String(cString: strerror(code)))
        }
    }

    /// Whether this macOS lets a spawned process be its own responsible process.
    public static var canDisclaimResponsibility: Bool { setDisclaim != nil }

    /// Starts `executable` (symlinks resolved first, so the process is the real binary) with
    /// `arguments` and `environment`, its output appended to `logPath`. Returns its pid.
    @discardableResult
    public static func spawn(executable: String, arguments: [String], logPath: String,
                             environment: [String: String] = ProcessInfo.processInfo.environment,
                             disclaimResponsibility: Bool = true) throws -> pid_t {
        let path = realPath(executable) ?? executable

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // Its own session (no controlling terminal, out of the app's process group), only the
        // descriptors set up below, default signal handlers and an empty mask.
        let setsid: Int32 = 0x0400 // POSIX_SPAWN_SETSID
        let cloexecDefault: Int32 = 0x4000 // POSIX_SPAWN_CLOEXEC_DEFAULT
        let flags = setsid | cloexecDefault | Int32(POSIX_SPAWN_SETSIGDEF) | Int32(POSIX_SPAWN_SETSIGMASK)
        posix_spawnattr_setflags(&attributes, Int16(truncatingIfNeeded: flags))
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for signal in 1..<NSIG where signal != SIGKILL && signal != SIGSTOP { sigaddset(&defaults, signal) }
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        var mask = sigset_t()
        sigemptyset(&mask)
        posix_spawnattr_setsigmask(&attributes, &mask)
        if disclaimResponsibility, let setDisclaim {
            _ = setDisclaim(&attributes, 1)
        }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, logPath, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        posix_spawn_file_actions_adddup2(&actions, 1, 2)

        let argv = ([path] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, path, &actions, &attributes, argv, envp)
        guard rc == 0 else { throw SpawnError(code: rc, executable: path) }
        // Reap it when it exits while this app still runs; after the app quits launchd does.
        Thread.detachNewThread {
            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0, errno == EINTR {}
        }
        return pid
    }

    /// The executable macOS holds responsible for `pid` (whose privacy permissions its TCC
    /// checks use), from the private `responsibility_get_responsible_for_pid`; nil when unknown.
    /// Read only: nothing is asked of TCC.
    public static func responsibleExecutable(of pid: pid_t) -> String? {
        typealias Responsible = @convention(c) (pid_t, UnsafeMutablePointer<pid_t>, UnsafeMutablePointer<UInt64>,
                                                UnsafeMutablePointer<Int>, UnsafeMutablePointer<CChar>) -> Int32
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_responsible_for_pid") else { return nil }
        let function = unsafeBitCast(symbol, to: Responsible.self)
        var responsible: pid_t = 0
        var unique: UInt64 = 0
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        var length = buffer.count
        let rc = function(pid, &responsible, &unique, &length, &buffer)
        guard rc == 0, buffer[0] != 0 else { return nil }
        return String(cString: buffer)
    }

    /// `realpath(3)`: every link resolved (`URL.resolvingSymlinksInPath` would also drop
    /// `/private`, which is a link the other way).
    public static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private typealias SetDisclaim = @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, Int32) -> Int32

    /// `responsibility_spawnattrs_setdisclaim`, looked up once (RTLD_DEFAULT).
    private static let setDisclaim: SetDisclaim? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_spawnattrs_setdisclaim") else { return nil }
        return unsafeBitCast(symbol, to: SetDisclaim.self)
    }()
}
