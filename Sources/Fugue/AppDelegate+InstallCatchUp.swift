import AppKit
import CTerminal
import Foundation
import FugueServerSettingsKit

/// What catching up with the install keeps on the app delegate (`InstallCatchUp.swift`).
final class InstallCatchUpSupport {
    /// Left by the process before this one: this launch follows its relaunch.
    var launchStamp: AppRelaunchStamp?
    /// Logout, restart or shutdown is under way: a server that stops now is not coming back.
    var systemPoweringOff = false
    /// The server is being stopped for its update.
    var applyingServerUpdate = false
    /// The app is quitting to be reopened.
    var relaunching = false
    var relaunchProcess: Process?
    var observesPowerOff = false

    // Tests put a scratch install, their own server and a recorded relaunch here.
    var installedAppOverride: URL?
    var relaunchOverride: ((AppRelaunchCommand) -> Bool)?
    var serverStarterOverride: (() -> FugueServerClient?)?
    var bootTime: () -> Date? = { SystemBoot.time }
}

extension AppDelegate {
    /// The install this app belongs to; nil for `swift run` and tests.
    var installedApp: URL? { catchUp.installedAppOverride ?? FugueInstall.fugueApp() }

    /// Whether this run catches up by itself: an app that can be reopened as it is. A debug,
    /// demo or QA run, and one that names its state through the environment, is left alone.
    var catchesUpWithInstall: Bool {
        if catchUp.relaunchOverride != nil { return true }
        guard NSClassFromString("XCTestCase") == nil else { return false }
        #if DEBUG
        guard debugExecutionMode == .interactive else { return false }
        #endif
        return AppRelaunchCommand.canRelaunch(bundlePath: Bundle.main.bundleURL.path, arguments: CommandLine.arguments,
                                              environment: ProcessInfo.processInfo.environment)
    }

    /// The sessions of this Mac's server that windows show.
    var localServerModels: [WorkspaceModel] {
        allLiveModels.filter { !$0.isClosed && !$0.isRemoteSession && $0.serverClient != nil }
    }

    /// Windows show sessions of a server that is gone: their terminals are dead, or (PTY
    /// holders) wait for the next server to take them over.
    var hasSessionsOfALostServer: Bool {
        localServerModels.contains { $0.serverClient?.isConnected == false }
    }

    /// The windows' lost server left its terminals running for the next server (a restart that
    /// kept them, or a crash of a server with holders; `terminalsOutliveConnection`).
    var lostServerTerminalsOutlive: Bool {
        let lost = localServerModels.compactMap(\.serverClient).filter { !$0.isConnected }
        return !lost.isEmpty && lost.allSatisfy(\.terminalsOutliveConnection)
    }

    // MARK: - Launch

    /// Called once at launch, before the sessions open: takes what the process before this one
    /// left, and has `InstallCatchUpController` follow the install from the next turn of the run
    /// loop on (after the launch's own pass, `reopenSessionsAtLaunch`).
    @MainActor func connectInstallCatchUp() {
        catchUp.launchStamp = sessionDefaults.flatMap { AppRelaunchStamp.take(from: $0) }
        if !catchUp.observesPowerOff {
            catchUp.observesPowerOff = true
            NSWorkspace.shared.notificationCenter.addObserver(
                self, selector: #selector(systemWillPowerOff(_:)), name: NSWorkspace.willPowerOffNotification, object: nil)
        }
        guard catchesUpWithInstall else { return }
        let controller = InstallCatchUpController.shared
        controller.automation = { FugueAppUpdater.shared.automation }
        controller.readDisk = { [weak self] in
            InstallCatchUpController.DiskReading(app: RunningBuild.current(),
                                                 server: self?.installedApp.flatMap(FugueInstall.installedServer(in:)))
        }
        controller.actions = installCatchUpActions()
        controller.onChanged = { [weak self] in self?.refreshInstallCatchUpMenu() }
        DispatchQueue.main.async { controller.start() }
    }

    @MainActor func installCatchUpActions() -> InstallCatchUpController.Actions {
        var actions = InstallCatchUpController.Actions()
        actions.serverRestartIdle = { [weak self] automation, userRequested in
            self?.serverRestartIdleDecision(automation: automation, userRequested: userRequested) ?? .deferInstall(reason: "noProvider")
        }
        actions.appRelaunchIdle = { [weak self] automation in
            guard let self else { return .deferInstall(reason: "noProvider") }
            return AppRelaunchIdlePolicy.evaluate(self.appRelaunchIdleContext(automation: automation))
        }
        actions.serverBusyTerminals = { FugueServerRuntime.shared?.busyTerminals() }
        actions.restartServerSilently = { [weak self] done in
            guard let self else { done(false); return }
            self.restartStaleServerSilently(completion: done)
        }
        actions.confirmServerUpdate = { [weak self] in self?.confirmServerUpdate() ?? false }
        actions.applyServerUpdate = { [weak self] userInitiated in self?.applyServerUpdate(userInitiated: userInitiated) ?? false }
        actions.relaunch = { [weak self] reason, userInitiated in
            self?.relaunchApp(reason: reason, userInitiated: userInitiated) ?? false
        }
        actions.serverStatusChanged = { [weak self] running in self?.serverStatusChanged(running: running) ?? false }
        actions.serverCaughtUp = {
            // The Fugue Host of the replaced bundle exits shortly after handing its terminals over.
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { FugueAppUpdater.pruneRetiredBundles() }
        }
        actions.waitNoticeShownRevision = { [weak self] in
            self?.sessionDefaults?.string(forKey: Self.serverWaitNoticeShownRevisionKey)
        }
        actions.setWaitNoticeShownRevision = { [weak self] revision in
            self?.sessionDefaults?.set(revision, forKey: Self.serverWaitNoticeShownRevisionKey)
        }
        return actions
    }

    /// The server update whose "waits for agents" notice was shown (`InstallCatchUpController`).
    static let serverWaitNoticeShownRevisionKey = "InstallCatchUp.serverWaitNoticeShownRevision"

    /// The launch's sessions. A stale server is first brought up to the install when nothing can
    /// be lost by it (`ServerUpdatePolicy.atLaunch`), so the sessions open once, on the new server.
    func reopenSessionsAtLaunch() -> Bool {
        finishServerUpdateAtLaunch()
        return reopenSessions()
    }

    /// Opens what there is to open: the sessions saved for a server that went away
    /// (`restoreAfterServerRestartIfDue`), else the live sessions of the server, else what the
    /// last run saved. False when nothing opened.
    func reopenSessions() -> Bool {
        if restoreAfterServerRestartIfDue() { return true }
        if reattachLiveServerSessions() {
            // The one-shot restore an update relaunch armed was for this launch, and the server
            // kept the sessions: spent, unless sessions still wait for a server that went away.
            if let defaults = sessionDefaults, SessionRestore.pendingServerRestart(defaults) == nil {
                _ = SessionRestore.consumeOneShotUpdateRestore(defaults)
            }
            return true
        }
        return restoreSavedSessions()
    }

    /// Restarts this Mac's server before any window opens when it is stale against the install
    /// and `ServerUpdatePolicy.atLaunch` allows it: at once when it runs no terminal, or, on a
    /// launch that follows an update relaunch, when the sessions the quit just saved hold every
    /// terminal it runs and none of them would be lost for good.
    func finishServerUpdateAtLaunch() {
        guard catchesUpWithInstall, let defaults = sessionDefaults, let app = installedApp,
              let client = FugueServerRuntime.shared, client.isConnected,
              let info = try? client.fetchServerInfo(timeout: 1.5) else { return }
        let freshness = info.freshness(against: app)
        guard case .stale(_, let installed) = freshness else { return }
        let saved = SessionRestore.shouldSaveOnShutdown(defaults) ? SessionRestore.saved(in: defaults) : nil
        let decision = ServerUpdatePolicy.atLaunch(
            freshness: freshness, terminals: info.block_count, terminalsSurviveRestart: info.terminalsSurviveRestart,
            followsUpdateRelaunch: catchUp.launchStamp != nil, hasSavedSessions: saved?.windows.isEmpty == false,
            risk: { self.serverRestartRisk(of: client, savedIn: saved) })
        guard decision == .restartSilently || decision == .restartAndRestore,
              ServerUpdateAttempt.allows(defaults, revision: installed.revision) else { return }
        ServerUpdateAttempt.note(defaults, revision: installed.revision)
        if info.terminalsSurviveRestart {
            // The terminals go on in the install's server; the launch attaches to them as usual.
            // A server that refuses (a terminal started outside a holder) is left as it is.
            if FugueServerRuntime.restartKeepingTerminals(client) { _ = startLocalServer(in: client.stateDirectory) }
            return
        }
        if decision == .restartAndRestore {
            // If anything stops this launch from here on, the next one restores.
            let wasArmed = SessionRestore.hasOneShotUpdateRestore(defaults)
            SessionRestore.markOneShotUpdateRestore(defaults)
            if SessionRestore.pendingServerRestart(defaults) == nil {
                SessionRestore.markServerRestart(
                    ServerRestartRestore(savedAt: Date(), bootTime: catchUp.bootTime(), armedOneShot: !wasArmed), in: defaults)
            }
        }
        // Whether or not it stopped in time, the launch goes on with the server there is then:
        // the install's, or the old one still running, whose sessions are attached as usual.
        FugueServerRuntime.stop(client, waitingForExitOf: Int32(clamping: info.server_pid))
        _ = startLocalServer(in: client.stateDirectory)
    }

    /// Starts (or connects to) the install's server.
    @discardableResult
    func startLocalServer(in directory: URL? = nil) -> FugueServerClient? {
        if let start = catchUp.serverStarterOverride { return start() }
        return FugueServerRuntime.bootstrapIfAvailable(stateDirectory: directory ?? stateDirectory)
    }

    // MARK: - Sessions saved for a server that goes away

    /// This Mac's server is going away, or went: the sessions are saved for the server that
    /// comes next, also with "Restore sessions on launch" off (the one-shot restore is armed).
    /// While the agents still run this is the save that finds them; afterwards a save keeps what
    /// the last one found (`keepingAgentsOfPanesWhoseServerWentAway`). False when no window shows
    /// a session of the server: there is nothing to bring back.
    @discardableResult
    func armRestoreAfterServerRestart() -> Bool {
        guard let defaults = sessionDefaults else { return false }
        let pending = SessionRestore.pendingServerRestart(defaults)
        guard !localServerModels.isEmpty else { return pending != nil }
        let wasArmed = SessionRestore.hasOneShotUpdateRestore(defaults)
        SessionRestore.markOneShotUpdateRestore(defaults)
        guard saveSessionsForRestore() != nil else {
            if !wasArmed { _ = SessionRestore.consumeOneShotUpdateRestore(defaults) }
            return pending != nil
        }
        if pending == nil {
            SessionRestore.markServerRestart(
                ServerRestartRestore(savedAt: Date(), bootTime: catchUp.bootTime(), armedOneShot: !wasArmed), in: defaults)
        }
        return true
    }

    /// Restores the sessions saved for a server that went away onto the server running now, when
    /// it no longer runs them. Sessions it does run (it is still the same server, or another
    /// client made them meanwhile) are attached instead of made again. False when nothing was
    /// due: the caller attaches as usual.
    func restoreAfterServerRestartIfDue() -> Bool {
        guard let defaults = sessionDefaults, let marker = SessionRestore.pendingServerRestart(defaults) else { return false }
        guard marker.isCurrent(bootTime: catchUp.bootTime()) else {
            // The Mac restarted since: "Restore sessions on launch" alone decides.
            SessionRestore.clearServerRestart(defaults, spendingOneShot: true)
            return false
        }
        guard !windows.contains(where: { !$0.model.isClosed }),
              let client = FugueServerRuntime.shared, client.isConnected,
              let state = try? client.fetchState() else { return false }
        guard let saved = SessionRestore.saved(in: defaults) else {
            SessionRestore.clearServerRestart(defaults, spendingOneShot: true)
            return false
        }
        let running = Set(state.sessions.flatMap { $0.windows.flatMap { $0.blocks.map(\.uuid) } })
        let lost = saved.droppingSessions(runningIn: running)
        guard !lost.windows.isEmpty else {
            // The server still runs them. One that only just said it is stopping may yet go.
            if Date().timeIntervalSince(marker.savedAt) > 60 { SessionRestore.clearServerRestart(defaults, spendingOneShot: true) }
            return false
        }
        SessionRestore.clearServerRestart(defaults)
        _ = SessionRestore.consumeOneShotUpdateRestore(defaults)
        // `take` counts restores that end without a quit and gives a snapshot up after two.
        guard SessionRestore.take(from: defaults) != nil, restoreSessions(lost) > 0 else { return false }
        for dto in state.sessions where !allLiveModels.contains(where: { !$0.isClosed && $0.controlID == dto.uuid }) {
            listServerSession(dto, client: client)
        }
        // As `restoreSavedSessions` keeps it: a crash before the first autosave still has it.
        if SessionRestore.isEnabled(defaults) { SessionRestore.save(saved, to: defaults) }
        DispatchQueue.main.asyncAfter(deadline: .now() + SessionRestore.confirmationDelay) { [weak self] in
            if self != nil { SessionRestore.confirmRestore(defaults) }
        }
        return true
    }

    /// Lists a session the server already had in the first window, after the restored ones.
    private func listServerSession(_ dto: ServerSessionSnapshotDTO, client: FugueServerClient) {
        guard let window = windows.first(where: { !$0.model.isClosed }) else { return }
        let model = makeServerModel(dto, client: client, store: window.model.sessionStore)
        configureModel(model)
        listInMirrors(model)
    }

    /// `FugueServerMonitor`'s status changed. Sessions of a server that is gone are saved if
    /// nothing saved them yet (a crash or `kill` says nothing first), and once a server runs
    /// again the app reopens itself: the launch restores them. True when that relaunch is held
    /// back (a dialog is up, or the app reopened itself too often in a row): the notice offers it.
    ///
    /// A server that runs again and took the terminals over (PTY holders) has the windows
    /// reattach in place first (`reattachSessionsOfRestartedServer`): nothing is saved, armed or
    /// relaunched for them. While no server answers after losing a server whose terminals live on,
    /// nothing is saved or armed either: the next server takes them over. Only sessions the next
    /// server does not run fall back to the save and relaunch.
    func serverStatusChanged(running: Bool) -> Bool {
        if running, let client = FugueServerRuntime.shared, client.isConnected { reattachSessionsOfRestartedServer(client) }
        guard !terminationPending, !catchUp.relaunching, !catchUp.applyingServerUpdate, !localServerRestarting,
              catchesUpWithInstall, hasSessionsOfALostServer, let defaults = sessionDefaults else { return false }
        if lostServerTerminalsOutlive, !running || FugueServerRuntime.shared?.isConnected != true { return false }
        if SessionRestore.pendingServerRestart(defaults) == nil, !catchUp.systemPoweringOff { armRestoreAfterServerRestart() }
        guard running, FugueServerRuntime.shared?.isConnected == true,
              SessionRestore.pendingServerRestart(defaults) != nil else { return false }
        // A quit that would stop to ask (a busy program in this process) is the user's to start.
        guard NSApp?.modalWindow == nil, AutoRelaunchBudget.allows(defaults),
              QuitConfirmation.busyPrograms(in: allLiveModels).isEmpty else { return true }
        return !relaunchApp(reason: .serverRestarted, userInitiated: false)
    }

    // MARK: - What a restart of the server would cost

    /// Before any window opens: from the server's own state, and what the quit saved.
    func serverRestartRisk(of client: FugueServerClient, savedIn saved: SessionRestoreSnapshot?) -> ServerRestartRisk {
        var risk = ServerRestartRisk(busy: client.busyTerminals())
        guard let state = try? client.fetchState() else {
            risk.busy = nil
            return risk
        }
        let savedPanes = saved?.savedPanes ?? [:]
        for session in state.sessions {
            for window in session.windows {
                for block in window.blocks where block.exited == nil {
                    guard let record = savedPanes[block.uuid] else { risk.unsaved += 1; continue }
                    if record.agent != nil { continue }
                    if !TerminalPane.hostedForegroundIsInteractiveShell(pid: block.pid, foregroundGroup: block.foreground_group) {
                        risk.unresumable.append([block.label, block.title, block.program_name].compactMap { $0 }.first { !$0.isEmpty } ?? "Terminal")
                    }
                }
            }
        }
        return risk
    }

    /// While the app runs: from the panes its windows show.
    func serverRestartRisk() -> ServerRestartRisk {
        let client = FugueServerRuntime.shared
        var risk = ServerRestartRisk(busy: client?.busyTerminals())
        var shown = Set<UUID>()
        for model in localServerModels {
            for pane in model.panes.values where !pane.isClosed && shown.insert(pane.id).inserted {
                if pane.relaunchWouldEndItsProgram { risk.unresumable.append(pane.label ?? pane.title) }
            }
        }
        if let running = (try? client?.fetchServerInfo(timeout: 1.0))?.block_count {
            risk.unsaved = max(0, running - shown.count)
        }
        return risk
    }

    /// `AppUpdateIdlePolicy` on a restart of the server: the windows not in use, no agent working
    /// and nothing that would end for good, by this app's panes and by the server's own word
    /// (`server.busy_terminals`), which also knows terminals no window here shows.
    func serverRestartIdleDecision(automation: AppUpdateAutomation, userRequested: Bool) -> AppUpdateIdleDecision {
        var context = updateIdleContext(for: .serverRestart, automation: automation,
                                        userRequestedIdleInstall: userRequested, hasReadyUpdate: true)
        guard AppUpdateIdlePolicy.evaluate(context) == .installNow else { return AppUpdateIdlePolicy.evaluate(context) }
        let risk = serverRestartRisk()
        // A server from before `server.busy_terminals` cannot say; this app's own panes did, above.
        let serverCanSay = FugueServerRuntime.shared?.features?.contains(serverBusyTerminalsFeature) == true
        if (risk.busy == nil && serverCanSay) || !risk.agentsMidTurn.isEmpty { context.anyAgentWorking = true }
        if !risk.unresumable.isEmpty || risk.unsaved > 0 { context.anyForegroundProgramRunning = true }
        return AppUpdateIdlePolicy.evaluate(context)
    }

    func appRelaunchIdleContext(automation: AppUpdateAutomation) -> AppRelaunchIdleContext {
        let liveWindows = windows.filter { !$0.model.isClosed }
        let anyInput = CGEventType(rawValue: ~0) ?? .null
        return AppRelaunchIdleContext(
            automation: automation,
            appIsActive: NSApp.isActive,
            hasKeyWindow: NSApp.keyWindow != nil,
            secondsSinceUserInput: CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput),
            anyModalOrSheetPresented: NSApp.modalWindow != nil || liveWindows.contains { $0.attachedSheet != nil },
            endsLocalPrograms: allLiveModels.contains { model in
                !model.isClosed && model.panes.values.contains {
                    !$0.isClosed && !$0.isServerBacked && ($0.tabAttention?.state == 1 || $0.relaunchWouldEndItsProgram)
                }
            })
    }

    // MARK: - Applying the server's update

    /// Asked before a restart the user chose, when it would cost something: agents that are busy
    /// (`server.busy_terminals`), programs that cannot be resumed, terminals no window shows.
    @MainActor func confirmServerUpdate() -> Bool {
        // Its terminals keep running: nothing to ask.
        if localServerTerminalsSurviveRestart() { return true }
        let risk = serverRestartRisk()
        guard risk.needsConfirmation else { return true }
        return (confirmServerStopOverride ?? Self.askServerStop)(true, ServerUpdateConfirmation.detail(risk))
    }

    /// The server's update, keeping the sessions: they are saved while the agents still run (the
    /// one-shot restore armed), the server is stopped, and once it is gone the app reopens
    /// itself. The launch that follows starts the install's server and restores the sessions
    /// (`restoreAfterServerRestartIfDue`). If the app cannot be reopened the sessions stay saved
    /// for the next launch. False when it did not start.
    ///
    /// A server whose terminals survive the restart is restarted keeping them instead
    /// (`restartStaleServerSilently`): nothing is saved, and the app does not reopen itself.
    @discardableResult
    func applyServerUpdate(userInitiated: Bool) -> Bool {
        guard !terminationPending, !catchUp.applyingServerUpdate, !catchUp.relaunching, catchesUpWithInstall,
              let defaults = sessionDefaults, let client = FugueServerRuntime.shared, client.isConnected else { return false }
        if (try? client.fetchServerInfo(timeout: 1.0))?.terminalsSurviveRestart == true {
            restartStaleServerSilently { restarted in
                MainActor.assumeIsolated {
                    var running: ServerInfoDTO?
                    if restarted, case .running(let info) = FugueServerMonitor.shared.status { running = info }
                    InstallCatchUpController.shared.workEnded(server: running)
                }
            }
            return true
        }
        let revision = installedApp.flatMap(FugueInstall.installedServer(in:))?.revision
        if !userInitiated {
            guard ServerUpdateAttempt.allows(defaults, revision: revision), AutoRelaunchBudget.allows(defaults) else { return false }
        }
        ServerUpdateAttempt.note(defaults, revision: revision)
        let pid = (try? client.fetchServerInfo(timeout: 1.0)).map { Int32(clamping: $0.server_pid) }
        catchUp.applyingServerUpdate = true
        armRestoreAfterServerRestart()
        localServerStopping = true
        let activate = userInitiated || NSApp?.isActive == true
        DispatchQueue.global(qos: .userInitiated).async {
            let stopped = FugueServerRuntime.stop(client, waitingForExitOf: pid)
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.catchUp.applyingServerUpdate = false
                    if stopped, self.relaunchApp(reason: .serverUpdate, userInitiated: userInitiated, activate: activate) { return }
                    // The server would not stop, or the app could not be reopened. The sessions
                    // stay saved; a server that did stop is offered through its usual alert.
                    self.localServerStopping = false
                    if client.isConnected, let defaults = self.sessionDefaults {
                        // It never took the request: nothing went away.
                        SessionRestore.clearServerRestart(defaults, spendingOneShot: true)
                    }
                    InstallCatchUpController.shared.workEnded()
                }
            }
        }
        return true
    }

    /// A stale server is restarted without a word when nothing can be lost: it runs no terminal,
    /// or its terminals survive the restart (PTY holders). Those are handed to the install's
    /// server and keep running; the windows reattach to it in place. `completion` (on the main
    /// queue) says whether it was restarted.
    func restartStaleServerSilently(completion: ((Bool) -> Void)? = nil) {
        guard !terminationPending, catchesUpWithInstall, !catchUp.applyingServerUpdate,
              let client = FugueServerRuntime.shared, client.isConnected else { completion?(false); return }
        catchUp.applyingServerUpdate = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            // Asked again now: a terminal may have opened since the last `server.info`.
            var started: ServerInfoDTO?
            if let info = try? client.fetchServerInfo(timeout: 1.0) {
                let replaced = info.terminalsSurviveRestart
                    ? FugueServerRuntime.restartKeepingTerminals(client)
                    : info.block_count == 0 && FugueServerRuntime.stop(client, waitingForExitOf: Int32(clamping: info.server_pid))
                if replaced { started = try? self?.startLocalServer(in: client.stateDirectory)?.fetchServerInfo(timeout: 1.5) }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.catchUp.applyingServerUpdate = false
                    // The monitor's next poll says so too; this keeps the stale one from being seen again.
                    if let started { FugueServerMonitor.shared.updateStatus(.running(started)) }
                    if started != nil, let current = FugueServerRuntime.shared, current.isConnected {
                        self?.reattachSessionsOfRestartedServer(current)
                    }
                    completion?(started != nil)
                }
            }
        }
    }

    // MARK: - Reopening the app

    /// Quits and reopens the app from its bundle on disk (`AppRelaunchCommand`). Its terminals
    /// run in the server and come back by reattaching, or by the restore a server restart armed.
    /// `activate` false reopens it behind what the user is doing. False when it did not start.
    @discardableResult
    func relaunchApp(reason: AppRelaunchReason, userInitiated: Bool, activate: Bool? = nil) -> Bool {
        guard !terminationPending, !catchUp.relaunching, catchesUpWithInstall else { return false }
        let defaults = preferredDefaults()
        // An app that keeps reopening itself unasked stops doing so; the menu still offers it.
        if !userInitiated, reason == .appReplaced, !AutoRelaunchBudget.allows(defaults) { return false }
        let toFront = activate ?? (userInitiated || NSApp?.isActive == true)
        let command = AppRelaunchCommand.make(
            bundlePath: Bundle.main.bundleURL.path, pid: getpid(), activate: toFront,
            hidden: !toFront && NSApp?.isHidden == true,
            arguments: CommandLine.arguments, environment: ProcessInfo.processInfo.environment)
        // With a stale server waiting, the quit saves the sessions as an app update's does, so
        // the launch can finish the server's update in the same pass.
        if reason == .appReplaced, MainActor.assumeIsolated({ InstallCatchUpController.shared.state.serverUpdateWaits }) {
            SessionRestore.markOneShotUpdateRestore(defaults)
        }
        AppRelaunchStamp(at: Date(), reason: reason, activate: toFront,
                         reopensWindows: windows.contains { !$0.model.isClosed }).write(to: defaults)
        if !userInitiated { AutoRelaunchBudget.note(defaults) }
        if let record = catchUp.relaunchOverride {
            guard record(command) else { AppRelaunchStamp.clear(defaults); return false }
            catchUp.relaunching = true
            return true
        }
        guard let process = command.run() else { AppRelaunchStamp.clear(defaults); return false }
        catchUp.relaunchProcess = process
        catchUp.relaunching = true
        AppDelegate.defaultTerminateApplication(NSApp)
        // A quit that never came about (something kept the app from terminating) reopens nothing.
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            guard let self, !self.terminationPending else { return }
            self.relaunchCancelled()
        }
        return true
    }

    /// The quit that was to reopen the app was cancelled: nothing reopens it later.
    func relaunchCancelled() {
        guard catchUp.relaunching else { return }
        catchUp.relaunching = false
        if let process = catchUp.relaunchProcess, process.isRunning { process.terminate() }
        catchUp.relaunchProcess = nil
        AppRelaunchStamp.clear(preferredDefaults())
        MainActor.assumeIsolated { InstallCatchUpController.shared.workEnded() }
    }

    @objc func systemWillPowerOff(_ notification: Notification) {
        catchUp.systemPoweringOff = true
    }

    // MARK: - Menu

    @MainActor @objc func updateFugueServer(_ sender: Any?) {
        InstallCatchUpController.shared.restartServerNow()
    }

    @MainActor @objc func relaunchUpdatedFugue(_ sender: Any?) {
        InstallCatchUpController.shared.relaunchNow()
    }
}

extension FugueServerRuntime {
    /// Asks the server `client` talks to (and no other) to stop, and waits until its process is
    /// gone: what starts next must not find the old one still listening. False when it would not
    /// take the request, or is still there after `timeout`.
    @discardableResult
    static func stop(_ client: FugueServerClient, waitingForExitOf pid: Int32?, timeout: TimeInterval = 8) -> Bool {
        do { try client.requestServerShutdown() } catch { return false }
        client.disconnect()
        if shared === client { shared = nil }
        guard let pid, pid > 0 else {
            Thread.sleep(forTimeInterval: 0.6)
            return true
        }
        let deadline = Date().addingTimeInterval(timeout)
        while kill(pid, 0) == 0 {
            if Date() >= deadline { return false }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return true
    }
}

extension TerminalPane {
    /// Whether the interactive shell itself holds the terminal of a block fugue-server hosts on
    /// this Mac (`pid` and `foregroundGroup` as the server reports them), asked of the kernel now:
    /// `isForegroundInteractiveShell(live:)` for a terminal no pane is attached to yet.
    static func hostedForegroundIsInteractiveShell(pid: Int32, foregroundGroup: Int32) -> Bool {
        guard pid > 0 || foregroundGroup > 0 else { return false }
        var metadata = TCProcessMetadata()
        var name = [CChar](repeating: 0, count: 256)
        var path = [CChar](repeating: 0, count: 1024)
        _ = tc_process_info_foreground_of(pid, foregroundGroup, &name, name.count, &path, path.count, &metadata)
        guard metadata.process > 0 else { return false }
        var isShell = false
        _ = tc_process_describe(metadata.process, nil, nil, 0, &isShell)
        return isShell
    }
}
