import Darwin
import Foundation

/// Reopening an app bundle of the install: a program whose bundle an update replaced reopens
/// itself (the helper, Deck), and the install prompt opens the copy it put in Applications.
///
/// A process cannot be opened again while it still runs (Launch Services brings the running copy
/// forward; the helper allows one instance), so a small shell waits for it to quit and then
/// opens the bundle with `open`. `open` hands its own environment to the app it starts, so the
/// shell gets this process's environment without any `FUGUE_*` variable: an app started from a
/// Fugue tab carries that tab's `FUGUE_PANE`, a state directory, a server socket, none of which
/// belong to the app that comes back.
public struct AppRelaunch: Equatable, Sendable {
    public var executable: String
    public var arguments: [String]
    public var environment: [String: String]

    /// How long the shell waits for the old process before it gives up (the app did not quit).
    public static let waitLimit = 60

    /// Waits while `$1` runs (at most `$2` seconds), then runs the rest of its arguments.
    static let script = """
    pid="$1"; limit="$2"; shift 2
    n=0
    while [ -n "$pid" ] && /bin/kill -0 "$pid" 2>/dev/null; do
        n=$((n + 1))
        [ "$n" -gt $((limit * 10)) ] && exit 1
        /bin/sleep 0.1
    done
    exec "$@"
    """

    /// `environment` without any `FUGUE_*` variable.
    public static func cleanEnvironment(_ environment: [String: String]) -> [String: String] {
        environment.filter { !$0.key.hasPrefix("FUGUE_") }
    }

    /// - Parameters:
    ///   - bundle: the app to open.
    ///   - arguments: its arguments.
    ///   - pid: the process to wait for first (this one, when an app reopens itself); nil opens
    ///     at once.
    ///   - activate: bring it forward; false opens it behind what the user is doing (`open -g`).
    public static func command(bundle: URL, arguments: [String] = [], waitingFor pid: pid_t?, activate: Bool,
                               environment: [String: String] = ProcessInfo.processInfo.environment,
                               openTool: String = "/usr/bin/open") -> AppRelaunch {
        var open = [openTool]
        if !activate { open.append("-g") }
        open.append(bundle.path)
        if !arguments.isEmpty { open += ["--args"] + arguments }
        return AppRelaunch(
            executable: "/bin/sh",
            arguments: ["-c", script, "fugue-reopen", pid.map(String.init) ?? "", String(waitLimit)] + open,
            environment: cleanEnvironment(environment))
    }

    /// Starts it detached (its own session: it outlives this process). False when it could not
    /// be started.
    @discardableResult
    public func spawn() -> Bool {
        (try? FugueServerSpawner.spawn(executable: executable, arguments: arguments, logPath: "/dev/null",
                                       environment: environment, disclaimResponsibility: false)) != nil
    }
}
