import AppKit
import Darwin
import Foundation

// What the menu bar helper and Fugue Agents do once `InstallFreshness` says something is behind the
// install on disk. The Terminal app has its own rules and, while it runs, decides when a stale
// server restarts: the two programs here act on a stale server only as `ServerCatchUp` says.

// MARK: - The Terminal app of an install

/// A running application, as far as these rules look at one.
public struct RunningProgram: Equatable, Sendable {
    public var pid: pid_t
    public var bundlePath: String?

    public init(pid: pid_t, bundlePath: String? = nil) {
        self.pid = pid
        self.bundlePath = bundlePath
    }
}

extension FugueInstall {
    /// The bundle identifier of the Terminal app at `app` (`Fugue.app`), from its `Info.plist`
    /// on disk: `local.fugue.terminal`, or a QA, debug or dev build's own.
    public static func terminalBundleIdentifier(of app: URL) -> String? {
        (infoOnDisk(of: app)?["CFBundleIdentifier"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The running applications with `identifier` (AppKit's list).
    public static func runningPrograms(withBundleIdentifier identifier: String) -> [RunningProgram] {
        NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
            .filter { !$0.isTerminated }
            .map { RunningProgram(pid: $0.processIdentifier, bundlePath: $0.bundleURL?.path) }
    }

    /// Whether the Terminal app of the install at `app` runs: a running application with that
    /// bundle's identifier, other than this process.
    ///
    /// - Parameter onlyAt: count only a copy that runs from this bundle (the install prompt asks
    ///   about the copy in Applications while it is itself a Terminal with the same identifier).
    public static func terminalAppIsRunning(
        of app: URL?,
        onlyAt location: URL? = nil,
        programs: (String) -> [RunningProgram] = FugueInstall.runningPrograms(withBundleIdentifier:),
        ownPID: pid_t = getpid()
    ) -> Bool {
        guard let app, let identifier = terminalBundleIdentifier(of: app) else { return false }
        return programs(identifier).contains { program in
            guard program.pid != ownPID else { return false }
            guard let location else { return true }
            guard let path = program.bundlePath else { return false }
            return ServerFreshness.samePath(path, location.path)
        }
    }
}

// MARK: - A stale server

/// Which program of the install asks.
public enum InstallProgram: Equatable, Sendable {
    case helper
    case deck
}

/// What the helper or Deck does about the server it found running.
public enum ServerCatchUpAction: Equatable, Sendable {
    /// Nothing to do or to show.
    case nothing
    /// The server is behind the install, restarting it ends nothing (it runs no terminal, or its
    /// terminals survive a restart and no agent is in the middle of a turn), and no Terminal app
    /// is there to decide: restart it on the install's binary without asking.
    case restartSilently
    /// The server is behind the install and restarting it would end terminals (or the Terminal
    /// app runs): show that an update is waiting and let the user start it.
    case offer(running: ServerBuildIdentity, installed: ServerBuildIdentity, terminalAppRunning: Bool)
    /// The server is behind the install and restarts by itself, its terminals running on, once no
    /// agent is in the middle of a turn (this program does it, or the Terminal app while that
    /// runs). Fugue Agents says so once it has waited a while, and offers to restart now, as the
    /// Terminal app does; the helper's menu has `offer` for it.
    case waiting(running: ServerBuildIdentity, installed: ServerBuildIdentity)
    /// The running server belongs to another install: say where it is from, nothing else.
    case foreign(executable: String)
}

public enum ServerCatchUp {
    /// - Parameters:
    ///   - blockCount: `server.info`'s `block_count`; nil (a server that does not say) counts as
    ///     "has terminals", so nothing is restarted without asking on a guess.
    ///   - terminalAppRunning: `FugueInstall.terminalAppIsRunning(of:)`. While it runs it decides
    ///     when the server restarts: the helper and Deck only show the update (Deck not when the
    ///     Terminal app is about to restart it without a word).
    ///   - silentRestartTried: this program already restarted the server for this installed
    ///     revision without asking, and it is still behind (an install whose `Info.plist` and
    ///     binary disagree): it is shown instead of restarted over and over.
    ///   - terminalsSurviveRestart: `ServerInfoDTO.terminalsSurviveRestart`. Its terminals are
    ///     kept by the restart, so they are no reason to ask; it waits, silently, while an agent
    ///     is in the middle of a turn.
    ///   - agentsMidTurn: `ServerHolders.agentsMidTurn` of `server.busy_terminals`; nil when it
    ///     could not be read (not known to be safe: asked again at the next reading). Read only
    ///     for a server whose terminals survive.
    public static func action(for program: InstallProgram, freshness: ServerFreshness, blockCount: Int?,
                              terminalAppRunning: Bool, silentRestartTried: Bool = false,
                              terminalsSurviveRestart: Bool = false, agentsMidTurn: Int? = nil) -> ServerCatchUpAction {
        switch freshness {
        case .current, .unknown:
            return .nothing
        case .foreign(let executable):
            return program == .helper ? .foreign(executable: executable) : .nothing
        case .stale(let running, let installed):
            if terminalAppRunning {
                let offer = ServerCatchUpAction.offer(running: running, installed: installed, terminalAppRunning: true)
                if program == .helper { return offer }
                if blockCount == 0 { return .nothing }
                guard terminalsSurviveRestart else { return offer }
                return agentsMidTurn == 0 ? .nothing : .waiting(running: running, installed: installed)
            }
            if blockCount == 0, !silentRestartTried { return .restartSilently }
            if terminalsSurviveRestart, !silentRestartTried {
                if agentsMidTurn == 0 { return .restartSilently }
                // An agent is mid-turn (or that cannot be read): the restart waits. The helper's
                // menu names the update, and Update Server… goes at once.
                return program == .helper ? .offer(running: running, installed: installed, terminalAppRunning: false)
                    : .waiting(running: running, installed: installed)
            }
            return .offer(running: running, installed: installed, terminalAppRunning: false)
        }
    }

    /// The menu's line for a waiting update: the running build and the installed one when both
    /// are known and differ (two builds can carry the same number, as local rebuilds do).
    public static func waitingLine(running: ServerBuildIdentity, installed: ServerBuildIdentity) -> String {
        if let from = running.build, let to = installed.build, !from.isEmpty, !to.isEmpty, from != to {
            return SL(format: "Server update waiting: build %@ → %@", from, to)
        }
        if let to = installed.build, !to.isEmpty, running.build == nil {
            return SL(format: "Server update waiting: build %@", to)
        }
        return SL("A server update is waiting")
    }

    /// The menu's line for a server of another install: the app it runs from.
    public static func foreignLine(executable: String, home: String = NSHomeDirectory()) -> String {
        SL(format: "Server runs from another install: %@", origin(ofExecutable: executable, home: home))
    }

    /// The outermost app bundle around `executable` (else the file itself), with `~` for the home
    /// folder.
    static func origin(ofExecutable executable: String, home: String) -> String {
        var shown = executable
        let parts = executable.split(separator: "/", omittingEmptySubsequences: true)
        if let index = parts.firstIndex(where: { $0.hasSuffix(".app") }) {
            shown = "/" + parts[...index].joined(separator: "/")
        }
        if !home.isEmpty, home != "/", shown == home || shown.hasPrefix(home + "/") {
            shown = "~" + shown.dropFirst(home.count)
        }
        return shown
    }
}

// MARK: - A program whose own bundle was replaced

/// Tells when the bundle a program runs from was replaced by another build, from readings taken
/// on a slow timer. One reading is not enough: while an update swaps the bundle in, its
/// `Info.plist` can be the new one before the rest is. The same new build has to be read twice
/// in a row, with the program's executable in place, and a bundle that cannot be read (missing,
/// half written, moved to the Trash) is never "replaced".
public struct ReplacedBundleWatch: Equatable, Sendable {
    private var pending: String?
    /// The build that replaced this one, once it is certain.
    public private(set) var replacedBy: String?

    public init() {}

    public var isReplaced: Bool { replacedBy != nil }

    /// Takes a reading (`RunningBuild.current()`, and whether the bundle's executable exists).
    /// Returns true when the bundle is known to be replaced.
    @discardableResult
    public mutating func note(_ build: RunningBuild?, executablePresent: Bool) -> Bool {
        guard let build, executablePresent, build.isReplaced else {
            // Unreadable, or the build that runs: start over. What was certain stays certain
            // only while the bundle still reads as another build.
            pending = nil
            if let build, executablePresent, !build.isReplaced { replacedBy = nil }
            return isReplaced
        }
        if pending == build.onDisk { replacedBy = build.onDisk }
        pending = build.onDisk
        return isReplaced
    }

    /// A reading of `bundle` as it is on disk now.
    public static func reading(of bundle: Bundle = .main) -> (build: RunningBuild?, executablePresent: Bool) {
        let executable = bundle.executableURL?.path ?? ""
        return (RunningBuild.current(bundle: bundle), FileManager.default.isExecutableFile(atPath: executable))
    }
}

public enum SelfReopenPolicy {
    /// Whether the menu bar helper reopens itself now that its bundle was replaced: not while
    /// its Settings window is open (then when that closes), and not in the middle of starting or
    /// stopping the server.
    public static func helperReopensNow(replaced: Bool, settingsWindowOpen: Bool, working: Bool) -> Bool {
        replaced && !settingsWindowOpen && !working
    }
}
