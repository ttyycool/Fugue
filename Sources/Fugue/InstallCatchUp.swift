import Foundation
import FugueServerSettingsKit

// An update replaces `Fugue.app` on disk; this Terminal and the server it talks to keep the code
// they started with (`InstallFreshness.swift`). The Terminal catches up on its own:
//
// - its own bundle replaced (a drag-install over the running app, another program's updater): it
//   reopens itself. Its terminals live in the server, so nothing ends;
// - the server stale against the install: it restarts the server. A server whose terminals run
//   in PTY holders hands them to the next server and nothing ends, so that happens without a word
//   as soon as no agent is in the middle of a turn, and the windows reattach in place
//   (`ServerComeback`). For any other server it ends every terminal,
//   so the sessions are saved first and restored afterwards, and it happens at once only when
//   nothing can be lost, else when idle or when the user says so;
// - the server restarted by something else (the menu bar helper, Fugue Agents, a crash): the
//   windows reattach in place when the next server took the terminals over, else it brings its
//   sessions back the same way.
//
// This file holds the decisions, as pure values; `InstallCatchUpController` keeps the state while
// the app runs and `AppDelegate+InstallCatchUp.swift` does what they decide.

// MARK: - What is waiting

/// What the Terminal knows about its install while it runs.
struct InstallCatchUpState: Equatable {
    /// This Mac's running server against the install. `.foreign` and `.unknown` are left alone.
    var server: ServerFreshness = .unknown
    /// The server's terminals (`server.info`'s `block_count`); nil while no server answers.
    var serverTerminals: Int?
    /// A restart keeps every terminal running (PTY holders, `ServerInfoDTO.terminalsSurviveRestart`).
    var serverTerminalsSurviveRestart = false
    /// This app's bundle, when another build replaced it on disk.
    var replacedApp: RunningBuild?
    /// The server restarted under this app and its sessions wait for a relaunch that did not
    /// happen by itself (a dialog was up, or it relaunched too often in a row).
    var sessionsAwaitRelaunch = false

    var serverUpdateWaits: Bool { server.isStale }
    var appRelaunchWaits: Bool { replacedApp != nil }

    /// The build the install's server is, for the notice.
    var installedServerBuild: String? {
        if case .stale(_, let installed) = server { return installed.build }
        return nil
    }

    var installedServerRevision: String? {
        if case .stale(_, let installed) = server { return installed.revision }
        return nil
    }
}

// MARK: - Restarting the server

/// What restarting this Mac's server would cost beyond closing its terminals and restoring them.
struct ServerRestartRisk: Equatable {
    /// `server.busy_terminals`; nil when the server could not say.
    var busy: [ServerBusyTerminalDTO]?
    /// Terminals running a program session restore cannot bring back (`ssh`, an editor, a dev
    /// server), by the name the user knows them by.
    var unresumable: [String] = []
    /// Terminals of the server that the sessions saved for the restore do not hold: no Terminal
    /// window shows them, so nothing would reopen them.
    var unsaved = 0

    /// Agents in the middle of a turn: working, or waiting on the user. A reply nobody has seen
    /// yet is not one: its conversation comes back with the reply in it.
    var agentsMidTurn: [ServerBusyTerminalDTO] { (busy ?? []).filter { $0.reason != "unseen" } }

    /// Every terminal is at its shell or runs an agent whose conversation the restore resumes,
    /// and none is in the middle of a turn. A server that cannot say what is busy is not known
    /// to be safe.
    var losesNothingForGood: Bool {
        busy != nil && agentsMidTurn.isEmpty && unresumable.isEmpty && unsaved == 0
    }

    /// A restart the user asked for goes ahead without a question only when nothing is named here.
    var needsConfirmation: Bool {
        guard let busy else { return true }
        return !busy.isEmpty || !unresumable.isEmpty || unsaved > 0
    }
}

enum ServerUpdateDecision: Equatable {
    /// Not stale, or not this install's server.
    case nothing
    /// No terminal runs in the server, or its terminals survive the restart and no agent is in
    /// the middle of a turn: restart it without a word, nothing can be lost.
    case restartSilently
    /// Save the sessions, restart the server and restore them, now.
    case restartAndRestore
    /// Scheduled for an idle moment that has not come (`reason` as `AppUpdateIdlePolicy` gives it).
    case wait(reason: String)
    /// The notice asks.
    case ask
}

enum ServerUpdatePolicy {
    /// At launch, before any window opens.
    ///
    /// A launch that follows an update relaunch (Sparkle's, or one this app made) finishes the
    /// update in the same pass, so the sessions come back once: the quit just saved them. It does
    /// so only when nothing would be lost for good. Any other launch attaches as usual and leaves
    /// it to `whileRunning`: what was saved at the last quit may be hours old.
    /// A server whose terminals survive the restart is restarted at once when no agent is in the
    /// middle of a turn (`ServerRestartRisk.agentsMidTurn`, from `server.busy_terminals`). With
    /// one, or a server that cannot say, the launch attaches as usual and `whileRunning` waits.
    static func atLaunch(freshness: ServerFreshness, terminals: Int, terminalsSurviveRestart: Bool = false,
                         followsUpdateRelaunch: Bool, hasSavedSessions: Bool, risk: () -> ServerRestartRisk) -> ServerUpdateDecision {
        guard freshness.isStale else { return .nothing }
        if terminals == 0 { return .restartSilently }
        if terminalsSurviveRestart {
            let risk = risk()
            return risk.busy != nil && risk.agentsMidTurn.isEmpty ? .restartSilently : .nothing
        }
        guard followsUpdateRelaunch, hasSavedSessions else { return .nothing }
        return risk().losesNothingForGood ? .restartAndRestore : .nothing
    }

    /// While the app runs. `idle` is `AppUpdateIdlePolicy`'s word on a restart of the server
    /// (`AppDelegate.serverRestartIdleContext`); it is asked only when the restart is scheduled.
    /// A server whose terminals survive the restart is restarted without a word, whatever the
    /// setting, once no agent is in the middle of a turn: `busyTerminals` is
    /// `server.busy_terminals` (nil when it could not be read, which waits too: whether a turn in
    /// flight survives its client reconnecting is not verified for every agent). It is asked only
    /// then; the controller asks again at its idle checks.
    static func whileRunning(freshness: ServerFreshness, terminals: Int?, terminalsSurviveRestart: Bool = false,
                             busyTerminals: () -> [ServerBusyTerminalDTO]? = { nil },
                             automation: AppUpdateAutomation, userRequestedWhenIdle: Bool,
                             idle: () -> AppUpdateIdleDecision) -> ServerUpdateDecision {
        guard freshness.isStale, let terminals else { return .nothing }
        if terminals == 0 { return .restartSilently }
        if terminalsSurviveRestart {
            guard let busy = busyTerminals() else { return .wait(reason: "busyUnknown") }
            return ServerRestartRisk(busy: busy).agentsMidTurn.isEmpty ? .restartSilently : .wait(reason: "agentWorking")
        }
        guard automation == .install || userRequestedWhenIdle else { return .ask }
        switch idle() {
        case .installNow: return .restartAndRestore
        case .deferInstall(let reason): return .wait(reason: reason)
        }
    }
}

/// The last server update the app made unasked, kept so one install's server is tried once: a
/// restart that leaves the server stale against the same install (a bundle whose server does not
/// say what it is) must not be repeated, each time closing every terminal. The notice and the
/// menu still offer it.
struct ServerUpdateAttempt: Codable, Equatable {
    static let defaultsKey = "installCatchUpServerAttempt"

    var revision: String
    var at: Date

    static func last(_ defaults: UserDefaults) -> ServerUpdateAttempt? {
        guard let data = defaults.data(forKey: defaultsKey) else { return nil }
        return try? JSONDecoder().decode(ServerUpdateAttempt.self, from: data)
    }

    /// Whether an unasked update to the install's `revision` may go ahead.
    static func allows(_ defaults: UserDefaults, revision: String?) -> Bool {
        guard let revision, !revision.isEmpty else { return false }
        return last(defaults)?.revision != revision
    }

    static func note(_ defaults: UserDefaults, revision: String?, now: Date = Date()) {
        guard let revision, !revision.isEmpty,
              let data = try? JSONEncoder().encode(ServerUpdateAttempt(revision: revision, at: now)) else { return }
        defaults.set(data, forKey: defaultsKey)
    }
}

/// What an idle check is about (`AppDelegate.updateIdleContext`).
enum UpdateIdleSubject: Equatable {
    /// The app quits and reopens: an app update, or its bundle replaced on disk.
    case appRelaunch
    /// This Mac's server restarts, ending every terminal it runs (a server without PTY holders).
    case serverRestart
}

// MARK: - Reopening the app

/// What a relaunch of the app (its bundle was replaced on disk) weighs. The relaunch keeps every
/// terminal of a server, so it only waits for the app not to be in use.
struct AppRelaunchIdleContext: Equatable {
    var automation: AppUpdateAutomation
    var appIsActive: Bool
    var hasKeyWindow: Bool
    /// Since the user last typed, clicked or scrolled anywhere.
    var secondsSinceUserInput: TimeInterval
    var anyModalOrSheetPresented: Bool
    /// A pane that runs in this process (a Debug build's local PTY) is busy: the relaunch ends it.
    var endsLocalPrograms = false
}

enum AppRelaunchIdlePolicy {
    /// Frontmost with a key window and input this recently is "being typed in".
    static let inputQuietTime: TimeInterval = 60

    static func evaluate(_ context: AppRelaunchIdleContext) -> AppUpdateIdleDecision {
        guard context.automation == .install else { return .deferInstall(reason: "automationOff") }
        if context.anyModalOrSheetPresented { return .deferInstall(reason: "modalPresented") }
        if context.endsLocalPrograms { return .deferInstall(reason: "programRunning") }
        if context.appIsActive, context.hasKeyWindow, context.secondsSinceUserInput < inputQuietTime {
            return .deferInstall(reason: "inUse")
        }
        return .installNow
    }
}

/// The process that reopens the app once this one has quit: `open` on the bundle at the same
/// path, so it is whatever build is on disk there now.
struct AppRelaunchCommand: Equatable {
    var executable: String
    var arguments: [String]
    var environment: [String: String]

    /// Waits for `$1` (this process) to exit, up to a minute, then opens the rest with `open`,
    /// again for a few seconds while it fails (the bundle is being written). A quit that is
    /// cancelled leaves the app running: nothing is opened then.
    static let script = """
    i=0
    while /bin/kill -0 "$1" 2>/dev/null && [ "$i" -lt 600 ]; do /bin/sleep 0.1; i=$((i+1)); done
    /bin/kill -0 "$1" 2>/dev/null && exit 1
    shift
    n=0
    until /usr/bin/open "$@"; do
      n=$((n+1)); [ "$n" -ge 20 ] && exit 1
      /bin/sleep 0.5
    done
    """

    /// - Parameters:
    ///   - activate: false opens the app behind what the user is doing (`open -g`): a relaunch
    ///     nobody asked for must not take the keyboard.
    ///   - hidden: the app was hidden, and comes back hidden (`open -j`).
    ///   - arguments: this process's own (`CommandLine.arguments`), passed on.
    ///   - environment: this process's; `FUGUE_*` and `NO_COLOR` do not go with it (a Fugue
    ///     opened from one of its own terminals has that terminal's).
    static func make(bundlePath: String, pid: Int32, activate: Bool, hidden: Bool = false,
                     arguments: [String] = [], environment: [String: String]) -> AppRelaunchCommand {
        var open: [String] = []
        if !activate { open.append("-g") }
        if hidden { open.append("-j") }
        open.append(bundlePath)
        let passed = passedArguments(arguments)
        if !passed.isEmpty { open += ["--args"] + passed }
        return AppRelaunchCommand(executable: "/bin/sh",
                                  arguments: ["-c", script, "fugue-relaunch", String(pid)] + open,
                                  environment: cleaned(environment))
    }

    static func cleaned(_ environment: [String: String]) -> [String: String] {
        environment.filter { !$0.key.hasPrefix("FUGUE_") && $0.key != "NO_COLOR" }
    }

    /// The arguments after the executable, without what the system added for one launch.
    static func passedArguments(_ arguments: [String]) -> [String] {
        Array(arguments.dropFirst()).filter { !$0.hasPrefix("-psn_") }
    }

    /// Whether this run can be reopened as it is. A run that names its state through the
    /// environment would come back without it, and a debug, demo or QA run is driven by whatever
    /// started it.
    static func canRelaunch(bundlePath: String, arguments: [String], environment: [String: String]) -> Bool {
        guard bundlePath.hasSuffix(".app") else { return false }
        if environment["FUGUE_STATE_DIR"]?.isEmpty == false || environment["FUGUE_SERVER_BIN"]?.isEmpty == false { return false }
        return !arguments.contains { ["--debug-socket", "--demo", "--qa"].contains($0) }
    }

    /// Starts it; nil when it could not be started.
    @discardableResult
    func run() -> Process? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        return process
    }
}

/// Why the app reopens itself.
enum AppRelaunchReason: String, Codable, Equatable {
    /// Sparkle installs an update and reopens the app.
    case appUpdate
    /// The bundle was replaced on disk.
    case appReplaced
    /// The server was stopped for its update; the next launch starts the install's.
    case serverUpdate
    /// The server restarted under the app: its sessions are restored by the next launch.
    case serverRestarted
}

/// Left in the preferences by a process about to be reopened, for the launch that follows.
struct AppRelaunchStamp: Codable, Equatable {
    static let defaultsKey = "installCatchUpRelaunch"
    /// A stamp older than this was not followed by its launch: the app was opened later, by hand.
    static let maximumAge: TimeInterval = 5 * 60

    var at: Date
    var reason: AppRelaunchReason
    /// False when the launch must not come to the front.
    var activate: Bool
    /// The app had windows open and reopened itself for the install: they come back also with
    /// "Show window on launch" off, which is about a launch the user makes.
    var reopensWindows: Bool

    func write(to defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }

    static func clear(_ defaults: UserDefaults) {
        if defaults.object(forKey: defaultsKey) != nil { defaults.removeObject(forKey: defaultsKey) }
    }

    /// Reads and forgets the stamp; nil without one, or with one too old to be this launch's.
    static func take(from defaults: UserDefaults, now: Date = Date()) -> AppRelaunchStamp? {
        guard let data = defaults.data(forKey: defaultsKey) else { return nil }
        defaults.removeObject(forKey: defaultsKey)
        guard let stamp = try? JSONDecoder().decode(AppRelaunchStamp.self, from: data) else { return nil }
        let age = now.timeIntervalSince(stamp.at)
        return age >= -5 && age <= maximumAge ? stamp : nil
    }
}

/// Relaunches nobody asked for, counted: a server that keeps restarting must not keep the app
/// reopening itself.
enum AutoRelaunchBudget {
    static let defaultsKey = "installCatchUpAutoRelaunches"
    static let limit = 3
    static let window: TimeInterval = 10 * 60

    static func recent(_ defaults: UserDefaults, now: Date = Date()) -> [Date] {
        ((defaults.array(forKey: defaultsKey) as? [Date]) ?? []).filter { now.timeIntervalSince($0) < window && $0 <= now.addingTimeInterval(5) }
    }

    static func allows(_ defaults: UserDefaults, now: Date = Date()) -> Bool {
        recent(defaults, now: now).count < limit
    }

    static func note(_ defaults: UserDefaults, now: Date = Date()) {
        defaults.set(recent(defaults, now: now) + [now], forKey: defaultsKey)
    }
}

// MARK: - Sessions saved for a server that goes away

/// Set when the Terminal saved its sessions because this Mac's server was going away (its own
/// update or Stop/Restart Server, `server.stopping` from whatever stops it, or the connection
/// lost): the next server gets them back (`AppDelegate.restoreAfterServerRestartIfDue`), also when
/// it already has sessions another client made, and also with "Restore sessions on launch" off.
struct ServerRestartRestore: Codable, Equatable {
    static let defaultsKey = "sessionRestoreAfterServerRestart"
    /// Two readings of the boot time this far apart are one boot (the clock was set meanwhile).
    static let bootTolerance: TimeInterval = 10 * 60

    var savedAt: Date
    /// When this Mac started (`SystemBoot.time`). After a restart of the Mac everything ended
    /// anyway, and "Restore sessions on launch" alone decides what reopens.
    var bootTime: Date?
    /// This arming also set `SessionRestore`'s one-shot flag, which goes when it does.
    var armedOneShot: Bool

    func isCurrent(bootTime now: Date?) -> Bool {
        guard let then = bootTime, let now else { return true }
        return abs(now.timeIntervalSince(then)) < Self.bootTolerance
    }
}

extension SessionRestore {
    static func pendingServerRestart(_ defaults: UserDefaults) -> ServerRestartRestore? {
        guard let data = defaults.data(forKey: ServerRestartRestore.defaultsKey) else { return nil }
        return try? JSONDecoder().decode(ServerRestartRestore.self, from: data)
    }

    static func markServerRestart(_ marker: ServerRestartRestore, in defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(marker) else { return }
        defaults.set(data, forKey: ServerRestartRestore.defaultsKey)
    }

    /// Forgets the marker. `spendingOneShot`: the one-shot flag it armed goes too, and with the
    /// setting off so does the snapshot that was kept only for it.
    static func clearServerRestart(_ defaults: UserDefaults, spendingOneShot: Bool = false) {
        guard let marker = pendingServerRestart(defaults) else {
            defaults.removeObject(forKey: ServerRestartRestore.defaultsKey)
            return
        }
        defaults.removeObject(forKey: ServerRestartRestore.defaultsKey)
        guard spendingOneShot, marker.armedOneShot else { return }
        _ = consumeOneShotUpdateRestore(defaults)
        if !isEnabled(defaults) { defaults.removeObject(forKey: snapshotKey) }
    }
}

enum SystemBoot {
    /// When this Mac started (`kern.boottime`); nil when the kernel does not say.
    static var time: Date? {
        var value = timeval()
        var size = MemoryLayout<timeval>.stride
        var name: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        guard sysctl(&name, 2, &value, &size, nil, 0) == 0, value.tv_sec > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(value.tv_sec) + TimeInterval(value.tv_usec) / 1_000_000)
    }
}

extension SessionRestoreSnapshot {
    /// The panes this snapshot saved, by the id they had in the run that saved it.
    var savedPanes: [UUID: Pane] {
        var panes: [UUID: Pane] = [:]
        _ = mappingPanes { pane in
            if let id = pane.previousPaneID { panes[id] = pane }
            return pane
        }
        return panes
    }

    /// The snapshot without the sessions `live` still runs (a session with any pane in `live`),
    /// for a restore onto a server that already has some of them: those are attached, not made
    /// again. Windows left without a session go, and with them the mirror windows that showed them.
    func droppingSessions(runningIn live: Set<UUID>) -> SessionRestoreSnapshot {
        guard !live.isEmpty else { return self }
        func runs(_ session: Session) -> Bool {
            SessionRestoreSnapshot(windows: [Window(frame: nil, sessions: [session], activeSession: 0)])
                .savedPanes.keys.contains { live.contains($0) }
        }
        var kept: [Window] = []
        // Each window's new index, and its sessions' new indexes, for the mirrors that name them.
        var windowIndex: [Int: Int] = [:]
        var sessionIndex: [Int: [Int: Int]] = [:]
        for (index, window) in windows.enumerated() {
            if let source = window.mirrorOf {
                guard let newSource = windowIndex[source], let sessions = sessionIndex[source] else { continue }
                var mirror = window
                mirror.mirrorOf = newSource
                mirror.activeSession = sessions[window.activeSession] ?? 0
                if let tabs = window.mirrorSelectedTabs {
                    mirror.mirrorSelectedTabs = sessions.sorted { $0.value < $1.value }.map { tabs.indices.contains($0.key) ? tabs[$0.key] : 0 }
                }
                kept.append(mirror)
                continue
            }
            var remaining: [Session] = []
            var map: [Int: Int] = [:]
            for (old, session) in window.sessions.enumerated() where !runs(session) {
                map[old] = remaining.count
                remaining.append(session)
            }
            guard !remaining.isEmpty else { continue }
            var copy = window
            copy.sessions = remaining
            copy.activeSession = map[window.activeSession] ?? 0
            windowIndex[index] = kept.count
            sessionIndex[index] = map
            kept.append(copy)
        }
        var result = self
        result.windows = kept
        return result
    }
}

// MARK: - The notice

/// What the capsule notice (`InstallCatchUpNoticeView`) shows; the same capsule as an app update's.
enum InstallCatchUpNotice: Equatable {
    /// The app's bundle was replaced on disk.
    case appReplaced(build: String)
    /// The install carries another server than the one running.
    case serverUpdate(build: String?)
    /// The server restarted and the sessions wait for a relaunch.
    case sessionsAwaitRelaunch
    /// The server's update waits for no agent to be mid-turn (its terminals survive the restart)
    /// and has for a while: it says so once, and offers to restart now.
    case serverUpdateWaiting(build: String?)
    /// Something is under way; no buttons.
    case working(InstallCatchUpWork)

    enum Kind: String, Equatable { case appReplaced, serverUpdate, serverUpdateWaiting, sessionsAwaitRelaunch, working }

    var kind: Kind {
        switch self {
        case .appReplaced: return .appReplaced
        case .serverUpdate: return .serverUpdate
        case .serverUpdateWaiting: return .serverUpdateWaiting
        case .sessionsAwaitRelaunch: return .sessionsAwaitRelaunch
        case .working: return .working
        }
    }

    /// English, the key of its translation.
    var title: String {
        switch self {
        case .appReplaced: return "Fugue Was Updated"
        case .serverUpdate, .serverUpdateWaiting: return "Fugue Server Update Ready"
        case .sessionsAwaitRelaunch: return "Fugue Server Restarted"
        case .working(.restartingServer): return "Restarting Fugue Server…"
        case .working(.relaunching): return "Relaunching Fugue…"
        }
    }

    var detail: String? {
        switch self {
        case .appReplaced: return "Relaunch to use it. Your terminals keep running"
        case .serverUpdate: return "Restarting closes your terminals and restores them"
        case .serverUpdateWaiting: return "Your terminals keep running. It restarts by itself once no agent is working"
        case .sessionsAwaitRelaunch: return "Relaunch Fugue to bring your sessions back"
        case .working: return nil
        }
    }

    var symbol: String {
        switch self {
        case .appReplaced: return "shippingbox.fill"
        case .serverUpdate, .serverUpdateWaiting: return "server.rack"
        case .sessionsAwaitRelaunch: return "arrow.clockwise.circle.fill"
        case .working: return ""
        }
    }

    /// The buttons, the quiet one first; the last is the prominent one.
    var actions: [InstallCatchUpAction] {
        switch self {
        case .appReplaced: return [.relaunchNow]
        case .serverUpdate: return [.restartServerWhenIdle, .restartServerNow]
        case .serverUpdateWaiting: return [.restartServerNow]
        case .sessionsAwaitRelaunch: return [.relaunchNow]
        case .working: return []
        }
    }

    var canBeDismissed: Bool { kind != .working }

    /// What a notice is about. The server's stays the same capsule while its restart runs.
    enum Subject { case app, server }
    var subject: Subject {
        switch self {
        case .appReplaced, .sessionsAwaitRelaunch, .working(.relaunching): return .app
        case .serverUpdate, .serverUpdateWaiting, .working(.restartingServer): return .server
        }
    }

    /// The notices for what waits, the one nearest the window's edge first. With "Install when
    /// Idle", or once the user chose "Restart when Idle" for the server, it happens by itself and
    /// nothing is shown; a dismissed notice stays away (the menu still offers it). The app's own
    /// relaunch goes first: it is cheap, and the launch that follows finishes the server's update
    /// when it can. A relaunch under way, or one the sessions wait for, is said alone.
    /// `serverAutomaticRefused`: the unasked update of the server will not be tried (again), so
    /// it is asked for whatever the setting.
    /// `serverWaitingDue`: the restart of a server whose terminals survive it has waited for
    /// agents mid-turn for `InstallCatchUpController.serverWaitNoticeDelay`, and this update was
    /// not shown before.
    static func visible(state: InstallCatchUpState, work: InstallCatchUpWork?, automation: AppUpdateAutomation,
                        dismissed: Set<Kind>, serverWhenIdle: Bool,
                        serverAutomaticRefused: Bool = false, serverWaitingDue: Bool = false) -> [InstallCatchUpNotice] {
        if work == .relaunching { return [.working(.relaunching)] }
        if work == nil, state.sessionsAwaitRelaunch, !dismissed.contains(.sessionsAwaitRelaunch) { return [.sessionsAwaitRelaunch] }
        var notices: [InstallCatchUpNotice] = []
        if let replaced = state.replacedApp, automation != .install, !dismissed.contains(.appReplaced) {
            notices.append(.appReplaced(build: replaced.onDisk))
        }
        if let work {
            notices.append(.working(work))
        } else if state.server.isStale, (state.serverTerminals ?? 0) > 0, !state.serverTerminalsSurviveRestart,
                  serverAutomaticRefused || (automation != .install && !serverWhenIdle),
                  !dismissed.contains(.serverUpdate) {
            notices.append(.serverUpdate(build: state.installedServerBuild))
        } else if serverWaitingDue, state.server.isStale, (state.serverTerminals ?? 0) > 0, state.serverTerminalsSurviveRestart,
                  !dismissed.contains(.serverUpdateWaiting) {
            notices.append(.serverUpdateWaiting(build: state.installedServerBuild))
        }
        return notices
    }
}

enum InstallCatchUpWork: Equatable { case restartingServer, relaunching }

enum InstallCatchUpAction: Hashable {
    case restartServerNow, restartServerWhenIdle, relaunchNow

    var title: String {
        switch self {
        case .restartServerNow: return "Restart Now"
        case .restartServerWhenIdle: return "Restart when Idle"
        case .relaunchNow: return "Relaunch Now"
        }
    }

    var isProminent: Bool { self == .restartServerNow || self == .relaunchNow }
}

/// The question a restart the user asked for puts first, when it would cost something
/// (`ServerRestartRisk.needsConfirmation`).
enum ServerUpdateConfirmation {
    static func detail(_ risk: ServerRestartRisk) -> String {
        var parts = [L("Restarting the server closes its terminals. Fugue then reopens your windows, tabs and splits and resumes agent conversations.")]
        if let busy = risk.busy, !busy.isEmpty { parts.append(QuitConfirmation.detail(busy)) }
        if !risk.unresumable.isEmpty {
            let listed = risk.unresumable.prefix(QuitConfirmation.listed)
            var lines = [L("These programs cannot be resumed and will end:")] + listed
            if risk.unresumable.count > listed.count { lines.append(L(format: "and %d more", risk.unresumable.count - listed.count)) }
            parts.append(lines.joined(separator: "\n"))
        }
        if risk.unsaved > 0 {
            parts.append(L(format: "%d terminals are not open in Fugue and will not come back.", risk.unsaved))
        }
        return parts.joined(separator: "\n\n")
    }
}
