import Foundation

// The headless updater (`Fugue.app/Contents/Helpers/FugueUpdater`, `apps/macos/Sources/FugueUpdater`) keeps
// an install current while the Terminal app, the only program that runs Sparkle itself, is
// closed: the "Fugue Server" menu bar helper runs it as a child process on a timer and reads
// the one line it prints. What both sides must agree on is here: the arguments, the decisions
// ("may a cycle start, download, install"), and the outcome line with its exit status.

/// What one run is asked to do.
public enum HeadlessUpdateMode: String, Sendable {
    /// Follow the install's `updateAutomation`: `notify` only looks, `download` and `install`
    /// install (nothing is interrupted while the Terminal app is closed, so they behave alike).
    case auto
    /// Only look, whatever the setting.
    case check
    /// Install, whatever the setting: the user asked ("Install Update" in the helper's menu).
    case install
}

/// What a cycle does once it may run.
public enum HeadlessUpdateAction: String, Sendable {
    /// Ask the feed whether an update exists; download nothing.
    case check
    /// Download, verify and install in place; relaunch nothing.
    case install
}

/// `FugueUpdater --app <Fugue.app> [--mode auto|check|install] [--force] [--timeout <seconds>]`
public struct HeadlessUpdateArguments: Equatable, Sendable {
    public static let usage = "usage: FugueUpdater --app <Fugue.app> [--mode auto|check|install] [--force] [--timeout <seconds>]"

    public struct UsageError: Error, Equatable, Sendable {
        public var message: String
    }

    /// The `Fugue.app` to update.
    public var appPath: String
    public var mode: HeadlessUpdateMode = .auto
    /// Ask the feed even when it was asked less than `AppUpdateSettings.checkIntervalSeconds` ago.
    public var force = false
    /// Overall limit for the run, in seconds; nil for the action's default.
    public var timeout: TimeInterval?

    public init(appPath: String, mode: HeadlessUpdateMode = .auto, force: Bool = false, timeout: TimeInterval? = nil) {
        self.appPath = appPath
        self.mode = mode
        self.force = force
        self.timeout = timeout
    }

    /// - Parameter argv: the process arguments, program name first.
    public init(_ argv: [String]) throws {
        var appPath: String?
        var index = 1
        func value(_ option: String) throws -> String {
            guard index + 1 < argv.count else { throw UsageError(message: "\(option) needs a value") }
            index += 1
            return argv[index]
        }
        while index < argv.count {
            switch argv[index] {
            case "--app":
                appPath = try value("--app")
            case "--mode":
                let raw = try value("--mode")
                guard let parsed = HeadlessUpdateMode(rawValue: raw) else { throw UsageError(message: "unknown mode \(raw)") }
                mode = parsed
            case "--force":
                force = true
            case "--timeout":
                let raw = try value("--timeout")
                guard let seconds = TimeInterval(raw), seconds > 0, seconds.isFinite else {
                    throw UsageError(message: "invalid timeout \(raw)")
                }
                timeout = seconds
            case let other:
                throw UsageError(message: "unknown argument \(other)")
            }
            index += 1
        }
        guard let appPath, !appPath.isEmpty else { throw UsageError(message: "--app is required") }
        self.appPath = appPath
    }

    /// The arguments after the program name that say the same.
    public var commandLine: [String] {
        var result = ["--app", appPath, "--mode", mode.rawValue]
        if force { result.append("--force") }
        if let timeout { result += ["--timeout", String(Int(timeout.rounded(.up)))] }
        return result
    }
}

/// Why a run did nothing, or stopped before installing.
public enum HeadlessUpdateDeferral: String, Sendable {
    /// The Terminal app runs: its own updater is in charge.
    case terminalRunning = "terminal_running"
    /// The feed was asked less than `AppUpdateSettings.checkIntervalSeconds` ago.
    case checkedRecently = "checked_recently"
    /// Another run for the same install holds the lock.
    case busy
    /// A personal hotspot or another metered network: no background download.
    case networkMetered = "network_metered"
    /// Low Data Mode: no background download.
    case networkLowData = "network_low_data"
    /// Replacing the bundle needs an administrator's password, which nothing here may ask for.
    case needsAuthorization = "needs_authorization"
    /// Sparkle's installer is already at work for this install, started by another session.
    case installInProgress = "install_in_progress"
    /// The feed offers something that is no plain replacement of the app (an installer package,
    /// or a notice with a link): left to the Terminal app.
    case needsTerminal = "needs_terminal"
}

/// The decision table of the headless updater.
public enum HeadlessUpdatePolicy {
    public static func action(mode: HeadlessUpdateMode, automation: AppUpdateAutomation) -> HeadlessUpdateAction {
        switch mode {
        case .check: return .check
        case .install: return .install
        case .auto: return automation == .notify ? .check : .install
        }
    }

    /// A run the user asked for is not held back by a metered network, like a check from the
    /// Terminal app's menu.
    public static func isUserInitiated(mode: HeadlessUpdateMode) -> Bool { mode == .install }

    public static let defaultCheckTimeout: TimeInterval = 2 * 60
    public static let defaultInstallTimeout: TimeInterval = 30 * 60

    public static func timeout(for action: HeadlessUpdateAction, requested: TimeInterval?) -> TimeInterval {
        requested ?? (action == .check ? defaultCheckTimeout : defaultInstallTimeout)
    }

    public struct StartContext: Equatable, Sendable {
        public var action: HeadlessUpdateAction
        public var terminalRunning: Bool
        /// Whether this run got the install's lock.
        public var lockAcquired: Bool
        /// Sparkle's `SULastCheckTime` for the install.
        public var lastCheck: Date?
        public var now: Date
        /// `--force`, or a run the user asked for.
        public var ignoresLastCheck: Bool
        /// Whether replacing the bundle would ask for an administrator's password.
        public var needsAuthorization: Bool
        public var checkInterval: TimeInterval

        public init(action: HeadlessUpdateAction, terminalRunning: Bool, lockAcquired: Bool, lastCheck: Date?,
                    now: Date, ignoresLastCheck: Bool, needsAuthorization: Bool,
                    checkInterval: TimeInterval = AppUpdateSettings.checkIntervalSeconds) {
            self.action = action
            self.terminalRunning = terminalRunning
            self.lockAcquired = lockAcquired
            self.lastCheck = lastCheck
            self.now = now
            self.ignoresLastCheck = ignoresLastCheck
            self.needsAuthorization = needsAuthorization
            self.checkInterval = checkInterval
        }
    }

    public struct Refusal: Equatable, Sendable {
        public var reason: HeadlessUpdateDeferral
        /// For `checkedRecently`: seconds until the feed may be asked again.
        public var retryAfter: TimeInterval?

        public init(_ reason: HeadlessUpdateDeferral, retryAfter: TimeInterval? = nil) {
            self.reason = reason
            self.retryAfter = retryAfter
        }
    }

    /// Whether a cycle may start; nil when it may.
    public static func refusalToStart(_ context: StartContext) -> Refusal? {
        if context.terminalRunning { return Refusal(.terminalRunning) }
        guard context.lockAcquired else { return Refusal(.busy) }
        if !context.ignoresLastCheck, let lastCheck = context.lastCheck {
            let elapsed = context.now.timeIntervalSince(lastCheck)
            // A time in the future is bogus (the clock moved): ask now, as Sparkle does.
            if elapsed >= 0, elapsed < context.checkInterval {
                return Refusal(.checkedRecently, retryAfter: context.checkInterval - elapsed)
            }
        }
        if context.action == .install, context.needsAuthorization { return Refusal(.needsAuthorization) }
        return nil
    }

    /// Whether the update just found may be downloaded; nil when it may.
    public static func refusalToDownload(terminalRunning: Bool, isExpensive: Bool, isConstrained: Bool,
                                         userInitiated: Bool) -> HeadlessUpdateDeferral? {
        if terminalRunning { return .terminalRunning }
        switch AppUpdateNetworkPolicy.pauseReason(isExpensive: isExpensive, isConstrained: isConstrained,
                                                  userInitiated: userInitiated) {
        case .lowDataMode: return .networkLowData
        case .hotspot: return .networkMetered
        case nil: return nil
        }
    }

    /// Whether the downloaded update may replace the bundle; nil when it may.
    public static func refusalToInstall(terminalRunning: Bool) -> HeadlessUpdateDeferral? {
        terminalRunning ? .terminalRunning : nil
    }
}

/// How one run ended: the line it prints and the status it exits with.
public struct HeadlessUpdateOutcome: Equatable, Sendable {
    public enum Kind: String, Sendable {
        /// The install is the newest the feed offers.
        case upToDate = "up_to_date"
        /// An update exists; nothing was downloaded.
        case available
        /// The bundle on disk was replaced.
        case installed
        /// Nothing was done, or the run backed out; see `reason`.
        case deferred
        case failed
        /// The install names no feed or no public key (local builds): nothing to do.
        case notConfigured = "not_configured"
    }

    public var kind: Kind
    /// The install's version and build when the run started.
    public var currentVersion: String?
    public var currentBuild: String?
    /// The update's version (`CFBundleShortVersionString`) and build (`CFBundleVersion`), when one
    /// was found.
    public var version: String?
    public var build: String?
    public var reason: HeadlessUpdateDeferral?
    /// With `checked_recently`: seconds until the feed may be asked again.
    public var retryAfter: Int?
    public var error: String?

    public init(_ kind: Kind, currentVersion: String? = nil, currentBuild: String? = nil, version: String? = nil,
                build: String? = nil, reason: HeadlessUpdateDeferral? = nil, retryAfter: Int? = nil, error: String? = nil) {
        self.kind = kind
        self.currentVersion = currentVersion
        self.currentBuild = currentBuild
        self.version = version
        self.build = build
        self.reason = reason
        self.retryAfter = retryAfter
        self.error = error
    }

    public static func failed(_ error: String) -> HeadlessUpdateOutcome { HeadlessUpdateOutcome(.failed, error: error) }

    public static let usageExitCode: Int32 = 2

    public var exitCode: Int32 {
        switch kind {
        case .upToDate: return 0
        case .failed: return 1
        case .notConfigured: return 3
        case .available: return 10
        case .installed: return 11
        case .deferred: return 20
        }
    }

    /// Marks a line as this program's, with the format's version.
    static let marker = "fugue_updater"
    static let formatVersion = 1

    /// The outcome as one line of JSON with sorted keys, for example
    /// `{"build":"612","current_build":"598","current_version":"0.4.0","fugue_updater":1,"outcome":"installed","version":"0.4.1"}`.
    public var line: String {
        var object: [String: Any] = [Self.marker: Self.formatVersion, "outcome": kind.rawValue]
        object["current_version"] = currentVersion
        object["current_build"] = currentBuild
        object["version"] = version
        object["build"] = build
        object["reason"] = reason?.rawValue
        object["retry_after"] = retryAfter
        object["error"] = error
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]),
              let text = String(data: data, encoding: .utf8) else {
            return "{\"\(Self.marker)\":\(Self.formatVersion),\"outcome\":\"\(kind.rawValue)\"}"
        }
        return text
    }

    public init?(line: String) {
        guard let data = line.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              object[Self.marker] as? Int == Self.formatVersion,
              let kind = (object["outcome"] as? String).flatMap(Kind.init(rawValue:)) else { return nil }
        self.kind = kind
        currentVersion = object["current_version"] as? String
        currentBuild = object["current_build"] as? String
        version = object["version"] as? String
        build = object["build"] as? String
        reason = (object["reason"] as? String).flatMap(HeadlessUpdateDeferral.init(rawValue:))
        retryAfter = object["retry_after"] as? Int
        error = object["error"] as? String
    }

    /// What a finished run said: the last outcome line in what it printed. A run that printed
    /// none (it is missing, crashed, was killed) counts as failed, so its caller treats every
    /// such case as "no update".
    public static func read(output: String, terminationStatus: Int32) -> HeadlessUpdateOutcome {
        for line in output.split(whereSeparator: \.isNewline).reversed() {
            if let outcome = HeadlessUpdateOutcome(line: String(line)) { return outcome }
        }
        return .failed("no outcome line (exit status \(terminationStatus))")
    }

    /// The update to offer in a menu ("Fugue x.y is available", "Install Update"): one that was
    /// found and not installed, where a run the user asks for would install it.
    public var offeredUpdate: OfferedUpdate? {
        guard let version, !version.isEmpty else { return nil }
        switch kind {
        case .available:
            return OfferedUpdate(version: version, build: build ?? "")
        case .deferred where reason == .networkMetered || reason == .networkLowData:
            return OfferedUpdate(version: version, build: build ?? "")
        default:
            return nil
        }
    }

    public struct OfferedUpdate: Equatable, Sendable {
        public var version: String
        public var build: String

        public init(version: String, build: String) {
            self.version = version
            self.build = build
        }
    }
}

/// When the menu bar helper runs the headless updater.
public enum HeadlessUpdateSchedule {
    /// After the helper starts: late enough that an app starting with it is up (the Terminal
    /// app then checks itself).
    public static let firstDelay: TimeInterval = 5 * 60
    public static let regularInterval: TimeInterval = 3 * 60 * 60
    public static let shortestInterval: TimeInterval = 5 * 60

    /// How long to wait after a run that ended with `outcome` (nil: none was started, for
    /// example because the Terminal app runs). A run that found the feed asked recently says
    /// when it may be asked again; the wait follows that, within the two bounds.
    public static func delay(after outcome: HeadlessUpdateOutcome?) -> TimeInterval {
        guard let outcome, outcome.kind == .deferred, outcome.reason == .checkedRecently,
              let retryAfter = outcome.retryAfter else { return regularInterval }
        return min(regularInterval, max(shortestInterval, TimeInterval(retryAfter) + 60))
    }
}

/// One update cycle at a time per install: an exclusive lock on a file named after the install's
/// identifier, in this user's temporary directory (the one the system assigns, whatever `TMPDIR`
/// says, so every process of the user agrees on it). The system drops the lock when the process
/// that holds it ends, however it ends: there is no stale lock to clean up.
public final class HeadlessUpdateLock {
    public enum Attempt {
        case acquired(HeadlessUpdateLock)
        /// Another process holds it.
        case busy
        /// The lock file could not be created or opened.
        case unavailable(String)
    }

    public let path: String
    private var descriptor: Int32

    private init(path: String, descriptor: Int32) {
        self.path = path
        self.descriptor = descriptor
    }

    deinit { release() }

    /// Where the lock files are kept unless a caller says otherwise.
    public static var defaultDirectory: String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let length = confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count)
        let base = length > 0 && length <= buffer.count
            ? buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
            : NSTemporaryDirectory()
        return (base as NSString).appendingPathComponent("fugue-updater")
    }

    public static func acquire(identifier: String, directory: String = defaultDirectory) -> Attempt {
        do {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            return .unavailable("\(directory): \(error.localizedDescription)")
        }
        let name = String(identifier.map { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" ? $0 : "_" })
        let path = (directory as NSString).appendingPathComponent(name + ".lock")
        let descriptor = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return .unavailable("\(path): \(String(cString: strerror(errno)))") }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(descriptor)
            return code == EWOULDBLOCK ? .busy : .unavailable("\(path): \(String(cString: strerror(code)))")
        }
        return .acquired(HeadlessUpdateLock(path: path, descriptor: descriptor))
    }

    public func release() {
        guard descriptor >= 0 else { return }
        flock(descriptor, LOCK_UN)
        close(descriptor)
        descriptor = -1
    }
}

/// Running the headless updater as a child process and reading what it said. Whatever goes
/// wrong with it (it is missing, cannot start, crashes, never ends) comes back as a failed
/// outcome: its caller is never stopped by it.
public enum HeadlessUpdateProcess {
    /// The updater ends itself at its own time limit; a caller waits this much longer before
    /// ending one that cannot.
    public static let defaultKillAfter: TimeInterval = HeadlessUpdatePolicy.defaultInstallTimeout + 60

    /// - Parameters:
    ///   - updater: the `FugueUpdater` executable.
    ///   - killAfter: when to end a child that is still running.
    ///   - completion: called once, on an arbitrary queue.
    /// - Returns: the running child, or nil when it could not be started (`completion` has then
    ///   been called with why).
    @discardableResult
    public static func run(updater: URL, arguments: HeadlessUpdateArguments, killAfter: TimeInterval = defaultKillAfter,
                           completion: @escaping (HeadlessUpdateOutcome) -> Void) -> Process? {
        let child = Process()
        child.executableURL = updater
        child.arguments = arguments.commandLine
        let output = Pipe()
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        child.terminationHandler = { child in
            // The updater prints one short line, which fits the pipe: reading it after the
            // child ended cannot have stalled the child.
            let data = output.fileHandleForReading.readDataToEndOfFile()
            completion(HeadlessUpdateOutcome.read(output: String(decoding: data, as: UTF8.self),
                                                  terminationStatus: child.terminationStatus))
        }
        do {
            try child.run()
        } catch {
            completion(.failed("cannot run \(updater.path): \(error.localizedDescription)"))
            return nil
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + killAfter) { [weak child] in
            if let child, child.isRunning { child.terminate() }
        }
        return child
    }
}
