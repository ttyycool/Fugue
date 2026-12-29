import AppKit
import Combine
import Foundation
import FugueServerSettingsKit

/// Keeps track, while the Terminal runs, of whether this Mac's server is stale against the
/// install and whether the app's own bundle was replaced on disk (`InstallCatchUpState`), and has
/// the app catch up when `ServerUpdatePolicy` / `AppRelaunchIdlePolicy` say so. It follows the one
/// update setting (`FugueAppUpdater.automation`): "Install when Idle" does it unasked at an idle
/// moment, the others show the capsule notice (`InstallCatchUpNotice`).
///
/// The server's side comes from the `server.info` `FugueServerMonitor` already polls; the disk is
/// read on a slow timer and when the app becomes active. A reading that differs from the last
/// one is taken only once it has stayed the same for `settleTime`: a bundle being copied over the
/// running app is half old and half new for a while, and an unreadable one says nothing.
@MainActor
final class InstallCatchUpController: ObservableObject {
    static let shared = InstallCatchUpController()

    /// What the install on disk says now.
    struct DiskReading: Equatable {
        /// This app's build against its bundle on disk; nil while the bundle cannot be read.
        var app: RunningBuild?
        /// The server the install carries; nil outside an install.
        var server: ServerBuildIdentity?
    }

    /// What the controller has the app do. `AppDelegate.connectInstallCatchUp` fills these in.
    struct Actions {
        /// `AppUpdateIdlePolicy` on a restart of the server.
        var serverRestartIdle: (_ automation: AppUpdateAutomation, _ userRequested: Bool) -> AppUpdateIdleDecision = { _, _ in .deferInstall(reason: "noProvider") }
        /// `AppRelaunchIdlePolicy` on a relaunch of the app.
        var appRelaunchIdle: (_ automation: AppUpdateAutomation) -> AppUpdateIdleDecision = { _ in .deferInstall(reason: "noProvider") }
        /// `server.busy_terminals`, nil when it could not be read: a restart of a server whose
        /// terminals survive waits while an agent is mid-turn.
        var serverBusyTerminals: () -> [ServerBusyTerminalDTO]? = { nil }
        /// Restarts a server that runs no terminal, or whose terminals survive the restart (they
        /// keep running and the windows reattach); `done` says whether it was restarted (not when
        /// a terminal had opened meanwhile in a server without holders, or the server would not
        /// stop).
        var restartServerSilently: (_ done: @escaping (Bool) -> Void) -> Void = { $0(false) }
        /// Asked before a restart the user chose: true to go on (it asks only when the restart
        /// would cost something, `ServerRestartRisk.needsConfirmation`).
        var confirmServerUpdate: () -> Bool = { true }
        /// Saves the sessions, stops the server and reopens the app; false when it did not start.
        var applyServerUpdate: (_ userInitiated: Bool) -> Bool = { _ in false }
        /// Reopens the app; false when it did not.
        var relaunch: (_ reason: AppRelaunchReason, _ userInitiated: Bool) -> Bool = { _, _ in false }
        /// The server's status changed: sessions whose server went away are saved, and brought
        /// back once a server runs again. True when sessions wait for a relaunch that was held back.
        var serverStatusChanged: (_ running: Bool) -> Bool = { _ in false }
        /// A stale server became the install's: what ran from the replaced bundle is going.
        var serverCaughtUp: () -> Void = {}
        /// The revision of the server update whose waiting notice was last shown, kept across
        /// launches so one update says it once.
        var waitNoticeShownRevision: () -> String? = { nil }
        var setWaitNoticeShownRevision: (String) -> Void = { _ in }
    }

    @Published private(set) var state = InstallCatchUpState()
    @Published private(set) var work: InstallCatchUpWork?
    @Published private(set) var dismissed: Set<InstallCatchUpNotice.Kind> = []
    /// The user chose "Restart when Idle" in the server's notice.
    @Published private(set) var serverWhenIdle = false

    var actions = Actions()
    var automation: () -> AppUpdateAutomation = { .download }
    var readDisk: () -> DiskReading = { DiskReading(app: nil, server: nil) }
    var now: () -> Date = { Date() }
    /// Called when what the menu offers may have changed.
    var onChanged: (() -> Void)?

    /// How long a changed reading of the disk must hold before it is believed.
    var settleTime: TimeInterval = 10
    static let diskCheckInterval: TimeInterval = 60
    static let idleCheckInterval: TimeInterval = 5

    private var adopted: DiskReading?
    private var candidate: (reading: DiskReading, since: Date)?
    private var lastInfo: ServerInfoDTO?
    private var subscriptions: [AnyCancellable] = []
    private var observers: [NSObjectProtocol] = []
    private var diskTimer: Timer?
    private var idleTimer: Timer?
    private var settleWork: DispatchWorkItem?
    private var evaluating = false
    /// How often a terminal-less server was restarted for each installed revision. A restart
    /// that leaves it stale is not repeated, and one that does not come about is tried a few
    /// times only.
    private var silentRestarts: [String: Int] = [:]
    static let silentRestartAttempts = 3
    /// The unasked update of the server did not start (it was tried for this install before, or
    /// the app reopened itself too often): not tried again until what waits changes, and the
    /// notice asks instead.
    @Published private(set) var automaticServerUpdateRefused = false
    /// How long the restart of a server whose terminals survive it waits for agents mid-turn
    /// before the notice says so.
    static let serverWaitNoticeDelay: TimeInterval = 60
    /// Since when, and for which installed revision, that restart has been waiting.
    private var serverWait: (revision: String, since: Date)?
    /// The waiting notice is due: it waited long enough and this update was not shown before.
    @Published private(set) var serverWaitNoticeDue = false
    /// The due notice was on screen and remembered as shown for its revision.
    private var serverWaitNoticeRecorded = false

    #if DEBUG
    /// A notice the regression scenarios show without a real update (`DebugControl`).
    @Published private(set) var debugNotice: InstallCatchUpNotice?
    func debugShow(_ notice: InstallCatchUpNotice?) {
        debugNotice = notice
        onChanged?()
    }
    #endif

    /// The notices on screen, the one nearest the window's edge first.
    var visibleNotices: [InstallCatchUpNotice] {
        #if DEBUG
        if let debugNotice { return [debugNotice] }
        #endif
        return InstallCatchUpNotice.visible(state: state, work: work, automation: automation(), dismissed: dismissed,
                                     serverWhenIdle: serverWhenIdle && !automaticServerUpdateRefused,
                                     serverAutomaticRefused: automaticServerUpdateRefused,
                                     serverWaitingDue: serverWaitNoticeDue)
    }

    /// The menu and the command palette offer the server's update while it waits, also after the
    /// notice was dismissed.
    var offersServerUpdate: Bool { state.serverUpdateWaits && work == nil }
    var offersRelaunch: Bool { (state.appRelaunchWaits || state.sessionsAwaitRelaunch) && work == nil }

    // MARK: - Lifecycle

    /// Starts following the server monitor and the disk. The app delegate calls it once, in an
    /// app that can reopen itself (`AppRelaunchCommand.canRelaunch`).
    func start(monitor: FugueServerMonitor? = nil) {
        guard diskTimer == nil else { return }
        let monitor = monitor ?? .shared
        // `$status` publishes before the monitor holds the value, and what follows may quit the
        // app: on the next turn of the main queue.
        monitor.$status.removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self] status in
            MainActor.assumeIsolated { self?.serverStatusChanged(status) }
        }.store(in: &subscriptions)
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.checkDisk() } })
        let timer = Timer(timeInterval: Self.diskCheckInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkDisk() }
        }
        timer.tolerance = Self.diskCheckInterval / 6
        RunLoop.main.add(timer, forMode: .common)
        diskTimer = timer
        checkDisk()
    }

    // MARK: - Knowing

    /// Reads the install on disk and takes the reading once it has settled.
    func checkDisk() {
        let reading = readDisk()
        let moment = now()
        if adopted == nil || reading == adopted {
            // The first reading is the bundle this process just started from.
            if adopted == nil, reading.app != nil || reading.server != nil { adopted = reading }
            candidate = nil
        } else if reading.app == nil {
            // Unreadable: an update is writing it. Not "replaced"; ask again.
            candidate = nil
            scheduleSettleCheck()
        } else if let waiting = candidate, waiting.reading == reading {
            if moment.timeIntervalSince(waiting.since) >= settleTime {
                adopted = reading
                candidate = nil
            } else {
                scheduleSettleCheck()
            }
        } else {
            candidate = (reading, moment)
            scheduleSettleCheck()
        }
        refreshState()
    }

    private func scheduleSettleCheck() {
        guard diskTimer != nil else { return }
        settleWork?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.checkDisk() } }
        settleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + settleTime + 0.5, execute: work)
    }

    /// `FugueServerMonitor`'s status, as it changes (every `server.info` it polls).
    func serverStatusChanged(_ status: FugueServerStatus) {
        switch status {
        case .running(let info):
            lastInfo = info
            takeInstalledServer(ranBy: info)
            sessionsAwaitRelaunch = work == nil && actions.serverStatusChanged(true)
        case .stopped, .unavailable:
            lastInfo = nil
            sessionsAwaitRelaunch = work == nil && actions.serverStatusChanged(false)
        case .starting, .restarting:
            return
        }
        refreshState()
    }

    /// A server that runs what the disk holds shows that its update is in place: that reading is
    /// taken at once instead of once it has settled. Otherwise a server restarted right after an
    /// update, by whatever program, would look stale against the install read before it: the
    /// notice would stay, and the server could be restarted once more.
    private func takeInstalledServer(ranBy info: ServerInfoDTO) {
        func freshness(_ installed: ServerBuildIdentity?) -> ServerFreshness {
            .evaluate(running: info.buildIdentity, reportsIdentity: info.reportsBuildIdentity, installed: installed)
        }
        guard adopted != nil, freshness(adopted?.server).isStale, let server = readDisk().server,
              freshness(server) == .current else { return }
        adopted?.server = server
    }

    /// As `Actions.serverStatusChanged` last answered.
    private var sessionsAwaitRelaunch = false

    private func refreshState() {
        var next = state
        next.sessionsAwaitRelaunch = sessionsAwaitRelaunch
        if let info = lastInfo {
            next.server = ServerFreshness.evaluate(running: info.buildIdentity, reportsIdentity: info.reportsBuildIdentity,
                                                   installed: adopted?.server)
            next.serverTerminals = info.block_count
            next.serverTerminalsSurviveRestart = info.terminalsSurviveRestart
        } else {
            next.server = .unknown
            next.serverTerminals = nil
            next.serverTerminalsSurviveRestart = false
        }
        next.replacedApp = adopted?.app.flatMap { $0.isReplaced ? $0 : nil }
        guard next != state else {
            updateIdleTimer()
            evaluate()
            return
        }
        if state.serverUpdateWaits, next.server == .current { actions.serverCaughtUp() }
        // What is no longer waiting can be offered again the next time it is.
        if !next.serverUpdateWaits || next.installedServerRevision != state.installedServerRevision {
            dismissed.remove(.serverUpdate)
            dismissed.remove(.serverUpdateWaiting)
            serverWhenIdle = false
            automaticServerUpdateRefused = false
            serverWait = nil
            serverWaitNoticeDue = false
            serverWaitNoticeRecorded = false
        }
        if !next.appRelaunchWaits { dismissed.remove(.appReplaced) }
        if !next.sessionsAwaitRelaunch { dismissed.remove(.sessionsAwaitRelaunch) }
        state = next
        stateChanged()
    }

    private func stateChanged() {
        updateIdleTimer()
        onChanged?()
        evaluate()
    }

    // MARK: - Applying

    /// True while something waits for an idle moment, so the idle conditions are asked again.
    var waitsForIdle: Bool {
        guard work == nil else { return false }
        let auto = automation() == .install
        if state.sessionsAwaitRelaunch { return true }
        if state.appRelaunchWaits, auto { return true }
        if state.serverUpdateWaits, (state.serverTerminals ?? 0) > 0, !state.serverTerminalsSurviveRestart,
           auto || serverWhenIdle, !automaticServerUpdateRefused { return true }
        // Terminals that survive: the restart waits, silently, for no agent to be mid-turn.
        if state.serverUpdateWaits, (state.serverTerminals ?? 0) > 0, state.serverTerminalsSurviveRestart { return true }
        return false
    }

    private func updateIdleTimer() {
        guard diskTimer != nil else { return }
        if waitsForIdle {
            guard idleTimer == nil else { return }
            let timer = Timer(timeInterval: Self.idleCheckInterval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.evaluate() }
            }
            RunLoop.main.add(timer, forMode: .common)
            idleTimer = timer
        } else {
            idleTimer?.invalidate()
            idleTimer = nil
        }
    }

    /// Does what the policies decide for what waits now. Safe to call at any time.
    func evaluate() {
        guard work == nil, !evaluating else { return }
        evaluating = true
        defer { evaluating = false }
        let automation = automation()
        // Sessions of a restarted server come back first: their windows show dead terminals.
        if state.sessionsAwaitRelaunch {
            sessionsAwaitRelaunch = actions.serverStatusChanged(lastInfo != nil)
            if state.sessionsAwaitRelaunch != sessionsAwaitRelaunch {
                state.sessionsAwaitRelaunch = sessionsAwaitRelaunch
                onChanged?()
            }
            if sessionsAwaitRelaunch { return }
        }
        // The app's own relaunch is cheap, and the launch that follows finishes the server's
        // update when nothing would be lost.
        if state.appRelaunchWaits, automation == .install,
           actions.appRelaunchIdle(automation) == .installNow {
            if perform(.relaunching, { actions.relaunch(.appReplaced, false) }) { return }
        }
        guard !automaticServerUpdateRefused || state.serverTerminals == 0 || state.serverTerminalsSurviveRestart else { return }
        switch ServerUpdatePolicy.whileRunning(
            freshness: state.server, terminals: state.serverTerminals,
            terminalsSurviveRestart: state.serverTerminalsSurviveRestart, busyTerminals: actions.serverBusyTerminals,
            automation: automation,
            userRequestedWhenIdle: serverWhenIdle, idle: { actions.serverRestartIdle(automation, serverWhenIdle) }
        ) {
        case .restartSilently:
            let revision = state.installedServerRevision ?? ""
            guard silentRestarts[revision, default: 0] < Self.silentRestartAttempts else { break }
            silentRestarts[revision, default: 0] += 1
            actions.restartServerSilently { [weak self] restarted in
                if restarted { self?.silentRestarts[revision] = Self.silentRestartAttempts }
            }
        case .restartAndRestore:
            if !perform(.restartingServer, { actions.applyServerUpdate(false) }) {
                automaticServerUpdateRefused = true
                updateIdleTimer()
                onChanged?()
            }
        case .wait where state.serverTerminalsSurviveRestart:
            noteServerWaiting()
        case .nothing, .wait, .ask:
            break
        }
    }

    /// The restart of a server whose terminals survive it waits for agents mid-turn: after
    /// `serverWaitNoticeDelay` the notice says so, once per update (also across launches).
    private func noteServerWaiting() {
        let revision = state.installedServerRevision ?? ""
        if serverWait?.revision != revision {
            serverWait = (revision, now())
            serverWaitNoticeRecorded = false
        }
        if !serverWaitNoticeDue {
            guard let since = serverWait?.since, now().timeIntervalSince(since) >= Self.serverWaitNoticeDelay,
                  actions.waitNoticeShownRevision() != revision else { return }
            serverWaitNoticeDue = true
            onChanged?()
        }
        // Remembered only once it is on screen: sessions that wait for a relaunch are said alone,
        // and the user has then not seen it yet.
        if !serverWaitNoticeRecorded, visibleNotices.contains(where: { $0.kind == .serverUpdateWaiting }) {
            serverWaitNoticeRecorded = true
            actions.setWaitNoticeShownRevision(revision)
        }
    }

    /// Shows `work` while `action` runs; back to no work when it did not start.
    private func perform(_ kind: InstallCatchUpWork, _ action: () -> Bool) -> Bool {
        work = kind
        guard action() else {
            work = nil
            updateIdleTimer()
            return false
        }
        updateIdleTimer()
        onChanged?()
        return true
    }

    /// What was under way ended without the app quitting (the server would not stop, the quit
    /// was cancelled): what waits is offered again.
    /// `server`: the one that runs now, when the work was its restart, so that what waited for it
    /// is not offered, or done, again before the monitor's status arrives here.
    func workEnded(server: ServerInfoDTO? = nil) {
        guard work != nil else { return }
        work = nil
        if let server {
            lastInfo = server
            takeInstalledServer(ranBy: server)
            refreshState()
        }
        stateChanged()
    }

    // MARK: - The user's choices

    func run(_ action: InstallCatchUpAction) {
        switch action {
        case .restartServerNow: restartServerNow()
        case .restartServerWhenIdle: restartServerWhenIdle()
        case .relaunchNow: relaunchNow()
        }
    }

    /// "Restart Now", and the menu's Update Fugue Server…: asks first when it would cost something.
    func restartServerNow() {
        guard state.serverUpdateWaits, work == nil, actions.confirmServerUpdate() else { return }
        _ = perform(.restartingServer, { actions.applyServerUpdate(true) })
    }

    func restartServerWhenIdle() {
        guard state.serverUpdateWaits, work == nil else { return }
        serverWhenIdle = true
        stateChanged()
    }

    func relaunchNow() {
        guard offersRelaunch else { return }
        let reason: AppRelaunchReason = state.sessionsAwaitRelaunch ? .serverRestarted : .appReplaced
        _ = perform(.relaunching, { actions.relaunch(reason, true) })
    }

    /// `×` on a notice, or ⇧⌘. for the one nearest the window's edge that can go (`kind` nil): it
    /// stays away until what it was about changes; the menu still offers it. True when it was
    /// showing.
    @discardableResult
    func dismissNotice(_ kind: InstallCatchUpNotice.Kind? = nil) -> Bool {
        #if DEBUG
        if debugNotice != nil { debugShow(nil); return true }
        #endif
        guard let notice = visibleNotices.first(where: { $0.canBeDismissed && (kind == nil || $0.kind == kind) }) else { return false }
        dismissed.insert(notice.kind)
        onChanged?()
        return true
    }
}
