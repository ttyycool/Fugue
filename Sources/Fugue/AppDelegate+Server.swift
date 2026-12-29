import AppKit
import Foundation
import FugueControlProtocol
import FugueServerSettingsKit

/// Sessions hosted by `fugue-server` (this Mac's, started with the app, or a remote host's):
/// reattaching on launch, restoring onto the server, remote-host commands, and the server's
/// settings and start/stop/restart.
extension AppDelegate {
    /// A window model for a session the server already has, listed last in `store` (at `index`
    /// when given).
    func makeServerModel(_ dto: ServerSessionSnapshotDTO, client: FugueServerClient, store: WorkspaceSessionStore, cwd: String? = nil,
                         at index: Int? = nil) -> WorkspaceModel {
        store.registry = sessionRegistry
        let model = WorkspaceModel(
            cwd: cwd ?? Self.existingDirectory(dto.cwd),
            defaults: preferredDefaults(),
            startShell: false,
            sessionStore: store,
            registerInStore: index == nil,
            sessionRegistry: sessionRegistry,
            controlID: dto.uuid,
            serverClient: client
        )
        if let index { store.register(model, at: index) }
        model.attachToServerSession(dto, client: client)
        return model
    }

    func restoreSessionsOnServer(_ snapshot: SessionRestoreSnapshot, client: FugueServerClient) -> Int {
        var opened = 0
        // Each restored window and its models by the record's session index, for its mirrors.
        var restored: [Int: (window: WorkspaceWindow, models: [Int: WorkspaceModel])] = [:]
        for (recordIndex, record) in snapshot.windows.enumerated() {
            if let source = record.mirrorOf {
                guard let mirrored = restored[source] else { continue }
                if restoreMirrorWindow(record, of: mirrored.window, models: mirrored.models) { opened += 1 }
                continue
            }
            guard !record.sessions.isEmpty else { continue }
            let store = WorkspaceSessionStore()
            var window: WorkspaceWindow?
            var activeModel: WorkspaceModel?
            var models: [Int: WorkspaceModel] = [:]

            for (index, session) in record.sessions.enumerated() {
                let firstTabCWD = Self.firstPaneCWD(in: session.tabs.first?.layout) ?? session.cwd
                let dir = Self.existingDirectory(firstTabCWD)
                let label = session.name.isEmpty ? nil : session.name
                // The session's default Feishu group and its first tab's route go back with it:
                // the server's sessions and terminals get new ids when it restarts.
                let firstTabRoute = session.tabs.first.flatMap {
                    $0.restoredFeishuRoute(routesRecorded: session.feishuRoutesRecorded == true)
                }
                let firstRestoredFromBlockID = Self.firstPane(in: session.tabs.first?.layout)?
                    .previousPaneID.map { "block:\($0.uuidString)" }
                let restoredFromSessionID = session.previousSessionID.map { "session:\($0.uuidString)" }
                guard let dto = try? client.createSession(
                    label: label, cwd: dir, restored: true,
                    feishuDefaultRoute: session.feishuDefaultRoute, feishuRoute: firstTabRoute,
                    restoredFromBlockID: firstRestoredFromBlockID,
                    restoredFromSessionID: restoredFromSessionID
                ) else { continue }
                let model = makeServerModel(dto, client: client, store: store, cwd: dir)
                // Splits, labels and agent conversations come back as a local restore brings them.
                model.restoreOnServer(session)
                models[index] = model
                if window == nil {
                    let w = WorkspaceWindow(model: model)
                    register(w)
                    window = w
                } else {
                    configureModel(model)
                }
                if index == record.activeSession { activeModel = model }
            }

            guard let window else { continue }
            restored[recordIndex] = (window, models)
            if let activeModel, activeModel !== window.model { window.setActiveSession(activeModel) }
            if let frame = record.frame?.rect, frame.width >= 200, frame.height >= 150,
               NSScreen.screens.contains(where: { $0.visibleFrame.intersects(frame) }) {
                window.setFrame(frame, display: false)
            }
            #if DEBUG
            if debugBackground { window.contentView?.layoutSubtreeIfNeeded(); opened += 1; continue }
            if debugExecutionMode == .passive { window.orderBack(nil); opened += 1; continue }
            #endif
            window.makeKeyAndOrderFront(nil)
            opened += 1
        }
        return opened
    }

    /// A saved mirror window (`SessionRestoreSnapshot.Window.mirrorOf`) opens again on the
    /// sessions just restored for `source`, showing the session and tabs it showed.
    private func restoreMirrorWindow(_ record: SessionRestoreSnapshot.Window, of source: WorkspaceWindow,
                                     models: [Int: WorkspaceModel]) -> Bool {
        var selection: [UUID: UUID] = [:]
        for (index, tab) in (record.mirrorSelectedTabs ?? []).enumerated() {
            guard let model = models[index], model.tabs.indices.contains(tab) else { continue }
            selection[model.controlID] = model.tabs[tab].id
        }
        guard let window = openMirrorWindow(of: source, activeSession: models[record.activeSession]?.controlID,
                                            selection: selection, reveal: false) else { return false }
        if let frame = record.frame?.rect, frame.width >= 200, frame.height >= 150,
           NSScreen.screens.contains(where: { $0.visibleFrame.intersects(frame) }) {
            window.setFrame(frame, display: false)
        }
        #if DEBUG
        if debugBackground { window.contentView?.layoutSubtreeIfNeeded(); return true }
        if debugExecutionMode == .passive { window.orderBack(nil); return true }
        #endif
        window.makeKeyAndOrderFront(nil)
        return true
    }

    static func firstPane(in layout: SessionRestoreSnapshot.Layout?) -> SessionRestoreSnapshot.Pane? {
        guard let layout else { return nil }
        switch layout {
        case .pane(let record): return record
        case .split(_, _, let first, _): return firstPane(in: first)
        }
    }

    static func firstPaneCWD(in layout: SessionRestoreSnapshot.Layout?) -> String? {
        firstPane(in: layout)?.cwd
    }

    /// Reattaches frontend windows to live persistent sessions hosted by `fugue-server`.
    @discardableResult
    func reattachLiveServerSessions() -> Bool {
        guard let client = FugueServerRuntime.shared, client.isConnected,
              let state = try? client.fetchState(),
              !state.sessions.isEmpty else { return false }
        let store = WorkspaceSessionStore()
        var primaryWindow: WorkspaceWindow?
        for sessionDTO in state.sessions {
            let model = makeServerModel(sessionDTO, client: client, store: store)
            if primaryWindow == nil {
                let win = WorkspaceWindow(model: model)
                register(win)
                primaryWindow = win
            } else {
                configureModel(model)
            }
        }
        if let win = primaryWindow {
            #if DEBUG
            if debugBackground { win.contentView?.layoutSubtreeIfNeeded(); return true }
            if debugExecutionMode == .passive { win.orderBack(nil); return true }
            #endif
            win.makeKeyAndOrderFront(nil)
            return true
        }
        return false
    }

    // MARK: - Remote hosts

    @MainActor @objc func newSessionOnHost(_ sender: Any?) {
        guard !terminationPending else { return }
        if let model = active ?? windows.first(where: { !$0.model.isClosed })?.model {
            model.presentNewSessionHostPage()
        }
    }

    @MainActor @objc func addRemoteHost(_ sender: Any?) {
        guard !terminationPending else { return }
        if let model = active ?? windows.first(where: { !$0.model.isClosed })?.model {
            model.presentAddRemoteHost()
        } else {
            AddRemoteHostWindowController.shared.present(over: NSApp.keyWindow)
        }
    }

    @MainActor @objc func manageRemoteHosts(_ sender: Any?) {
        guard !terminationPending else { return }
        if active == nil { newWindow(nil) }
        if let model = active ?? windows.first(where: { !$0.model.isClosed })?.model {
            model.pendingSettingsPage = .remoteHosts
            model.showSettings = true
        }
    }

    @MainActor func setupRemoteHostCallbacks() {
        let manager = RemoteHostManager.shared
        manager.onRemoteHostConnected = { [weak self] host, client, sessions, selectAfterConnect in
            self?.attachRemoteSessions(host: host, client: client, sessions: sessions, selectFirst: selectAfterConnect)
        }
        manager.onRemoteHostSessionAdded = { [weak self] host, client, dto, select in
            // Not selected (a client such as Fugue Agents asked for it): Fugue stays where it is.
            self?.attachRemoteSessions(host: host, client: client, sessions: [dto], selectFirst: select, bringForward: select)
        }
        manager.onRemoteHostUpdated = { [weak self] host in
            self?.updateRemoteHostMetadata(host: host)
        }
        manager.onRemoteHostDisconnected = { [weak self] hostID in
            self?.detachRemoteSessions(hostID: hostID)
        }
    }

    @MainActor private func updateRemoteHostMetadata(host: RemoteHostRecord) {
        let updatedName = host.displayName
        for model in allLiveModels where !model.isClosed && model.remoteHostID == host.id {
            model.remoteHostName = updatedName
        }
    }

    @MainActor private func attachRemoteSessions(
        host: RemoteHostRecord,
        client: FugueServerClient,
        sessions: [ServerSessionSnapshotDTO],
        selectFirst: Bool,
        bringForward: Bool = true
    ) {
        guard !sessions.isEmpty else { return }
        var targetWindow = (NSApp?.keyWindow as? WorkspaceWindow)
            ?? windows.first(where: { !$0.model.isClosed })
        var firstAttached: WorkspaceModel?

        for dto in sessions {
            if let existing = allLiveModels.first(where: { !$0.isClosed && $0.controlID == dto.uuid }) {
                if firstAttached == nil { firstAttached = existing }
                listInMirrors(existing)
                continue
            }
            if let window = targetWindow {
                let model = makeServerModel(dto, client: client, store: window.model.sessionStore, cwd: dto.cwd)
                configureModel(model)
                listInMirrors(model)
                if firstAttached == nil { firstAttached = model }
            } else {
                let model = makeServerModel(dto, client: client, store: WorkspaceSessionStore(), cwd: dto.cwd)
                let win = WorkspaceWindow(model: model)
                register(win)
                if bringForward { win.makeKeyAndOrderFront(nil) } else { win.orderBack(nil) }
                targetWindow = win
                if firstAttached == nil { firstAttached = model }
            }
        }
        if selectFirst, let firstAttached, let window = targetWindow {
            window.setActiveSession(firstAttached)
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
    }

    @MainActor private func detachRemoteSessions(hostID: UUID) {
        for window in windows where !window.model.isClosed {
            let store = window.model.sessionStore
            let remoteSessions = store.sessions.filter { !$0.isClosed && $0.remoteHostID == hostID }
            guard !remoteSessions.isEmpty else { continue }
            if window.model.remoteHostID == hostID {
                if let fallback = store.sessions.first(where: { !$0.isClosed && $0.remoteHostID != hostID }) {
                    window.setActiveSession(fallback)
                }
            }
            for session in remoteSessions where session !== window.model {
                session.detachAll()
            }
            if window.model.remoteHostID == hostID {
                let oldRemote = window.model
                if store.sessions.filter({ !$0.isClosed && $0.remoteHostID != hostID }).isEmpty {
                    let localCWD = FugueStateDirectory.effectiveHomeDirectoryURL().path
                    let fallback: WorkspaceModel
                    if let localClient = FugueServerRuntime.shared, localClient.isConnected,
                       let dto = try? localClient.createSession(label: nil, cwd: localCWD) {
                        fallback = makeServerModel(dto, client: localClient, store: store, cwd: localCWD)
                        configureModel(fallback)
                    } else {
                        store.registry = sessionRegistry
                        let next = WorkspaceModel(cwd: localCWD, defaults: preferredDefaults(), startShell: true,
                                                  sessionStore: store, sessionRegistry: sessionRegistry)
                        configureModel(next)
                        fallback = next
                    }
                    window.setActiveSession(fallback)
                }
                oldRemote.detachAll()
            }
        }
    }

    // MARK: - Fugue Agents

    /// Fugue Agents as this install carries it (`Contents/Applications/Fugue Agents.app`, or
    /// `Fugue Deck.app` in an install from before the rename), else an installed copy; nil when
    /// neither is there.
    static func fugueDeckURL(bundleURL: URL = Bundle.main.bundleURL) -> URL? {
        if let embedded = FugueInstall.deckApp(in: bundleURL) { return embedded }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: "dev.fugue.deck")
    }

    @MainActor @objc func openFugueDeck(_ sender: Any?) {
        guard let deck = Self.fugueDeckURL() else { NSSound.beep(); return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: deck, configuration: configuration)
    }

    // MARK: - The server's settings and status

    /// Window › Fugue Server Settings…: the "Fugue Server" menu bar helper's window (the server
    /// settings every client shares). The helper is the one server icon; this app has none.
    @MainActor @objc func openServerSettings(_ sender: Any?) {
        let client = FugueServerRuntime.shared
        let server = LocalFugueServer(
            stateDirectory: (client?.stateDirectory ?? FugueServerRuntime.defaultStateDirectory()).path,
            socketPath: client?.socketPath)
        if !FugueServerHelper.ensureRunning(server: server, showSettings: true) {
            // No helper in this build (`swift run`): this app's own Settings show the same items.
            manageRemoteHosts(sender)
        }
    }

    /// Window › Pair Mobile Device…: this Mac's pairing QR code and the relay are in Settings ›
    /// Remote Hosts (the helper's menu shows the QR code too).
    @MainActor @objc func pairMobileDevice(_ sender: Any?) {
        NSApp.activate(ignoringOtherApps: true)
        manageRemoteHosts(sender)
    }

    /// Diagnostics › Server's Start, Stop and Restart (the helper's menu has them too).
    @MainActor @objc func startFugueServer(_ sender: Any?) {
        let shellIntegrationDir = TerminalPane.shellIntegrationPath.map {
            URL(fileURLWithPath: $0).deletingLastPathComponent().path
        }
        FugueServerRuntime.lastShellIntegrationDir = shellIntegrationDir
        FugueServerMonitor.shared.startServerAsync(stateDirectory: self.stateDirectory) { [weak self] ok in
            guard ok, let self else { return }
            if self.windows.isEmpty {
                if !self.restoreAfterServerRestartIfDue(), !self.reattachLiveServerSessions() {
                    self.newWindow(nil)
                }
            }
        }
    }

    @MainActor @objc func restartFugueServer(_ sender: Any?) {
        guard localServerTerminalsSurviveRestart() else { restartServerEndingTerminals(); return }
        restartServerKeepingTerminals { [weak self] restarted in
            // It would not hand its terminals over (one was started outside a holder meanwhile):
            // a restart now ends them, which is asked about as before.
            guard !restarted, let self, FugueServerRuntime.shared?.isConnected == true,
                  !self.localServerTerminalsSurviveRestart() else { return }
            self.restartServerEndingTerminals()
        }
    }

    /// Restart Server on a server whose terminals end with it: asked first, the sessions saved
    /// and armed for the next server, which gets them back.
    @MainActor private func restartServerEndingTerminals() {
        guard confirmServerStop(restart: true) else { return }
        beginStoppingServer()
        FugueServerMonitor.shared.restartServerAsync(stateDirectory: self.stateDirectory) { [weak self] _ in
            self?.localServerStopping = false
        }
    }

    /// Whether restarting this Mac's server now keeps every terminal running (PTY holders), as
    /// the server says right now.
    func localServerTerminalsSurviveRestart() -> Bool {
        guard let client = FugueServerRuntime.shared, client.isConnected, client.remoteHostID == nil,
              let info = try? client.fetchServerInfo(timeout: 1.0) else { return false }
        return info.terminalsSurviveRestart
    }

    /// Restart Server on a server whose terminals survive it: nothing to ask, nothing saved or
    /// armed for a restore. The server hands its terminals to the next one, which this starts, and
    /// the windows reattach to it in place (`reattachSessionsOfRestartedServer`).
    @MainActor func restartServerKeepingTerminals(completion: ((Bool) -> Void)? = nil) {
        guard !localServerRestarting, let client = FugueServerRuntime.shared, client.isConnected else { completion?(false); return }
        localServerRestarting = true
        FugueServerMonitor.shared.updateStatus(.restarting)
        let directory = client.stateDirectory
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var started: FugueServerClient?
            if FugueServerRuntime.restartKeepingTerminals(client) { started = self?.startLocalServer(in: directory) }
            let info = try? started?.fetchServerInfo(timeout: 1.5)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { completion?(false); return }
                    self.localServerRestarting = false
                    if let info {
                        FugueServerMonitor.shared.updateStatus(.running(info))
                    } else if client.isConnected {
                        // It refused (a terminal it started itself would end): nothing stopped.
                        FugueServerMonitor.shared.refreshNow()
                    } else {
                        FugueServerMonitor.shared.updateStatus(.unavailable(L("Failed to restart Fugue Server")))
                    }
                    if let current = FugueServerRuntime.shared, current.isConnected { self.reattachSessionsOfRestartedServer(current) }
                    completion?(info != nil)
                }
            }
        }
    }

    /// Windows that show sessions of this Mac's server whose connection was lost go on with
    /// `client` when its server runs their terminals: it took them over as it started (a restart
    /// that kept them, or the holders a crash left; `last_start.source` other than `fresh`), or
    /// it is the same server (`ServerHolders.keepsTerminals`). Each such session's panes
    /// subscribe to their blocks again and get a fresh snapshot; nothing is relaunched, restored
    /// or opened twice. A session the server no longer has stays as it is, for the restore that
    /// existed before holders (`serverStatusChanged`). Returns how many sessions went on.
    @discardableResult
    func reattachSessionsOfRestartedServer(_ client: FugueServerClient) -> Int {
        guard client.remoteHostID == nil, client.isConnected else { return 0 }
        let lost = localServerModels.filter { $0.serverClient !== client && $0.serverClient?.isConnected != true }
        guard !lost.isEmpty, let info = try? client.fetchServerInfo(timeout: 1.5) else { return 0 }
        func keeps(_ model: WorkspaceModel) -> Bool {
            ServerHolders.keepsTerminals(ofServerStartedAt: model.serverClient?.serverStartedAt, features: info.features,
                                         holders: info.pty_holders, startedAt: info.started_at_ms)
        }
        let candidates = lost.filter(keeps)
        var state: ServerStateSnapshotDTO?
        if !candidates.isEmpty {
            guard let fetched = try? client.fetchState() else { return 0 }
            state = fetched
        }
        let sessions = Dictionary((state?.sessions ?? []).map { ($0.session_id, $0) }, uniquingKeysWith: { first, _ in first })
        var reattached = 0
        for model in candidates {
            guard !model.isClosed, let session = sessions[model.serverSessionID] else { continue }
            model.reattachToRestartedServer(session, client: client)
            reattached += 1
        }
        // What this server does not run ended: a save from here on keeps what the last one found
        // for those panes, and the restore that existed before holders brings them back.
        for model in lost where model.serverClient !== client {
            model.serverClient?.noteTerminalsLost()
        }
        // Nothing waits for a restore any more (one armed before the server was known to keep them).
        if reattached > 0, !hasSessionsOfALostServer, let defaults = sessionDefaults,
           SessionRestore.pendingServerRestart(defaults) != nil {
            SessionRestore.clearServerRestart(defaults, spendingOneShot: true)
        }
        return reattached
    }

    @MainActor @objc func stopFugueServer(_ sender: Any?) {
        guard confirmServerStop(restart: false) else { return }
        beginStoppingServer()
        FugueServerMonitor.shared.stopServerAsync { [weak self] in self?.localServerStopping = false }
    }

    /// Stopping the server ends the agents in its terminals. They are saved first, while they still
    /// run, and until the server is gone a save keeps them as this one recorded them. The save is
    /// armed for the server that comes next (`armRestoreAfterServerRestart`): it gets them back.
    private func beginStoppingServer() {
        armRestoreAfterServerRestart()
        localServerStopping = true
    }

    /// This Mac's server said it is stopping (`server.stopping`, `ServerStopNotice`), stopped by
    /// something other than this Terminal: the same save, while its agents still run. The client
    /// already counts its panes as gone (`isServerStopping`), so an agent this save does not find
    /// keeps the one the last save recorded. Nothing to do while a quit is under way: it saved.
    ///
    /// The save is armed for the server that comes next, also with "Restore sessions on launch"
    /// off (`armRestoreAfterServerRestart`). Not when the Mac is shutting down or the user is
    /// logging out: nothing comes next then, and only the setting decides what a login reopens.
    func localServerIsStopping() {
        guard !terminationPending, !localServerStopping else { return }
        if catchUp.systemPoweringOff { saveSessionsForRestore() } else { armRestoreAfterServerRestart() }
    }

    /// Stopping or restarting this Mac's server ends every terminal it runs. Quitting Fugue no
    /// longer does (`QuitConfirmation` leaves server terminals out), so this is where it asks:
    /// whenever the server has terminals, naming first the agents that are working, waiting on
    /// the user or hold a reply nobody has seen (`server.busy_terminals`, when the server has it).
    /// A restart of a server whose terminals survive it never comes here (`restartFugueServer`);
    /// stopping such a server says that a restart would keep them.
    @MainActor func confirmServerStop(restart: Bool) -> Bool {
        let info = FugueServerMonitor.shared.status.info
        let runningBlocks = info?.block_count ?? 0
        let busy = FugueServerRuntime.shared?.busyTerminals() ?? []
        guard runningBlocks > 0 || !busy.isEmpty else { return true }
        var detail = restart
            ? L("Restarting the server will close active terminal sessions hosted on it.")
            : L("Stopping the server will terminate active terminal sessions and pause Feishu sync.")
        if !restart, info?.terminalsSurviveRestart == true { detail += " " + L("Restarting the server instead keeps them running.") }
        if !busy.isEmpty { detail += "\n\n" + QuitConfirmation.detail(busy) }
        return (confirmServerStopOverride ?? Self.askServerStop)(restart, detail)
    }

    static func askServerStop(_ restart: Bool, _ detail: String) -> Bool {
        guard NSClassFromString("XCTestCase") == nil else { return true }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = restart ? L("Restart the Fugue Server?") : L("Stop the Fugue Server?")
        alert.informativeText = detail
        alert.addButton(withTitle: restart ? L("Restart Server") : L("Stop Server"))
        alert.addButton(withTitle: L("Cancel"))
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Models whose terminals run in `fugue-server` let go of them (the server keeps them);
    /// the others end their programs.
    func closeOrDetachAllLiveModels() {
        allLiveModels.forEach { if $0.serverClient != nil { $0.detachAll() } else { $0.closeAll() } }
    }

    /// Release builds run terminals only in `fugue-server`. When it cannot be started or reached
    /// no terminal opens, and this alert offers to try again (opening what the launch would have
    /// opened), to show the server's log, or to quit when no window is open.
    @MainActor func presentServerUnavailable() {
        guard !FugueServerRuntime.allowsLocalPTY, !serverUnavailableAlertShown, !terminationPending else { return }
        guard NSClassFromString("XCTestCase") == nil else { return }
        serverUnavailableAlertShown = true
        defer { serverUnavailableAlertShown = false }
        while true {
            let hasWindows = windows.contains { !$0.model.isClosed }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = L("Fugue Server is not running")
            var detail = L("Fugue runs every terminal in Fugue Server, and it could not be started or reached.")
            if case .unavailable(let reason) = FugueServerMonitor.shared.status, !reason.isEmpty {
                detail += "\n\n" + reason
            }
            alert.informativeText = detail
            alert.addButton(withTitle: L("Try Again"))
            alert.addButton(withTitle: L("Show Server Log"))
            alert.addButton(withTitle: hasWindows ? L("Cancel") : L("Quit Fugue"))
            NSApp.activate(ignoringOtherApps: true)
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                guard FugueServerRuntime.bootstrapIfAvailable(stateDirectory: stateDirectory) != nil else { continue }
                FugueServerMonitor.shared.refreshNow()
                if !windows.contains(where: { !$0.model.isClosed }) {
                    serverUnavailableAlertShown = false
                    if !reopenSessions() { newWindow(nil) }
                }
                return
            case .alertSecondButtonReturn:
                let log = FugueServerRuntime.defaultStateDirectory().appendingPathComponent("server.log")
                if FileManager.default.fileExists(atPath: log.path) {
                    NSWorkspace.shared.open(log)
                } else {
                    NSWorkspace.shared.activateFileViewerSelecting([log.deletingLastPathComponent()])
                }
            default:
                if !hasWindows { NSApp.terminate(nil) }
                return
            }
        }
    }

}
