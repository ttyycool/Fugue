import AppKit
import FugueServerSettingsKit
import ServiceManagement
import SwiftUI

struct HelperArguments {
    var stateDirectory: String?
    var socketPath: String?
    var showSettings = false
    var page: ServerSettingsPage?
    /// The section of `page` a page name of an earlier version stands for (`--page feishu`).
    var pageTarget: String?
    var permissionRequest: FugueServerHelper.PermissionRequest?
    /// Reopened by itself after an update replaced its bundle (`FugueServerHelper.reopenArguments`).
    var afterUpdate = false

    init(_ argv: [String]) {
        permissionRequest = FugueServerHelper.PermissionRequest(arguments: argv)
        var index = 1
        while index < argv.count {
            switch argv[index] {
            case "--state-dir" where index + 1 < argv.count:
                stateDirectory = argv[index + 1]; index += 1
            case "--socket" where index + 1 < argv.count:
                socketPath = argv[index + 1]; index += 1
            case FugueServerHelper.showSettingsArgument:
                showSettings = true
            case FugueServerHelper.afterUpdateArgument:
                afterUpdate = true
            case FugueServerHelper.pageArgument where index + 1 < argv.count:
                page = ServerSettingsPage.named(argv[index + 1])
                pageTarget = ServerSettingsPage.legacyTargets[argv[index + 1]]
                index += 1
            default:
                break
            }
            index += 1
        }
    }

    /// Started by an app that started or found the server (it names the server), by the server
    /// for a permission request, or by itself after an update, rather than at login or by hand.
    var startedByClient: Bool { stateDirectory != nil || permissionRequest != nil || afterUpdate }
}

@MainActor
final class HelperAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    let integrated: Bool
    let arguments: HelperArguments
    let server: LocalFugueServer
    let fugueApp: URL?
    private var statusItem: NSStatusItem?
    private var settingsWindow: ServerSettingsWindowController?
    private var settingsStore: ServerSettingsStore?
    private var monitor: ServerMonitor!
    private var working = false
    /// What the last reading of the server asks for (`ServerCatchUp`): the menu shows it.
    private var catchUp: ServerCatchUpAction = .nothing
    /// Readings in a row that asked for a restart without asking the user. It happens only after
    /// a few: an update is often followed within seconds by the Terminal app coming back, which
    /// then decides.
    private var silentRestartReadings = 0
    static let silentRestartSettle = 3
    /// Installed revisions this helper already restarted the server for without asking.
    private var silentRestartsTried: Set<String> = []
    /// Agents mid-turn on a stale server whose terminals survive a restart, as last read
    /// (`ServerHolders.agentsMidTurn`; nil until read, or when it could not be). The restart
    /// nobody asked for waits while any is.
    private var agentsMidTurn: Int?
    private var readingAgents = false
    private var bundleWatch = ReplacedBundleWatch()
    private var bundleTimer: Timer?
    /// The server start (`started_at_ms`) whose outdated PTY holders were last asked to hand
    /// their programs over: once per server, whoever started it (this helper, the Terminal app,
    /// Fugue Agents, a recovery after a crash).
    private var handedOverHoldersOf: Int64?
    private var handingOverHolders = false
    /// How often the helper looks whether an update replaced its own bundle.
    static let bundleCheckInterval: TimeInterval = 30

    init(arguments: HelperArguments, integrated: Bool) {
        self.integrated = integrated
        self.arguments = arguments
        var server = LocalFugueServer.standard()
        if let dir = arguments.stateDirectory { server = LocalFugueServer(stateDirectory: dir, socketPath: arguments.socketPath) }
        self.server = server
        fugueApp = FugueInstall.fugueApp()
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        ServerSettingsLocalization.language = ServerSettingsLanguage.resolve()
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = Self.icon()
        item.button?.toolTip = "Fugue Server"
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        statusItem = item

        monitor = ServerMonitor(server: server) { [weak self] status in self?.render(status) }
        monitor.start()
        bundleTimer = Timer.scheduledTimer(withTimeInterval: Self.bundleCheckInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkOwnBundle() }
        }

        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(showSettingsRequested(_:)),
            name: FugueServerHelper.showSettingsNotification, object: Bundle.main.bundleIdentifier)
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(permissionRequested(_:)),
            name: FugueServerHelper.requestPermissionNotification, object: Bundle.main.bundleIdentifier)

        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(revealIcon), name: FugueServerHelper.showIconNotification,
            object: Bundle.main.bundleIdentifier)
        if integrated {
            // The first manual restart after upgrading can have been initiated
            // by the old standalone menu. Only dismiss that same install's old UI.
            if let identifier = Bundle.main.bundleIdentifier {
                for app in NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
                    where app.processIdentifier != getpid()
                        && app.executableURL?.lastPathComponent == "FugueServerHelper"
                        && app.bundleURL?.resolvingSymlinksInPath().path == Bundle.main.bundleURL.resolvingSymlinksInPath().path {
                    app.terminate()
                }
            }
            // A stopped menu or a concurrent launch can be waiting for this server.
            DistributedNotificationCenter.default().postNotificationName(
                FugueServerHelper.integratedNotification, object: Bundle.main.bundleIdentifier,
                userInfo: ["socket": server.socketPath], deliverImmediately: true)
        } else {
            DistributedNotificationCenter.default().addObserver(
                self, selector: #selector(integratedStarted(_:)), name: FugueServerHelper.integratedNotification,
                object: Bundle.main.bundleIdentifier)
        }

        // At login, or opened by hand: the server comes up with it.
        if !integrated, !arguments.startedByClient, !server.isRunning() { startServer(nil) }
        if arguments.showSettings { showSettings(page: arguments.page, target: arguments.pageTarget) }
        if let request = arguments.permissionRequest { HelperPermissionPrompter.ask(request) }
        // Updates while the Terminal app is closed (HelperUpdateChecker.swift).
        HelperUpdateChecker.shared.start(fugueApp: fugueApp)
        // "Fugue Agents.app" beside Fugue.app in Applications: the helper may be the first program
        // of the install to start after an update (it reopens itself on the new build).
        DeckLauncherInstaller.runSoon(app: fugueApp)
    }

    @objc func revealIcon() { statusItem?.isVisible = true }

    @objc func integratedStarted(_ notification: Notification) {
        if !integrated, notification.userInfo?["socket"] as? String == server.socketPath {
            NSApp.terminate(nil)
        }
    }

    @objc func permissionRequested(_ notification: Notification) {
        guard let request = FugueServerHelper.PermissionRequest(userInfo: notification.userInfo) else { return }
        HelperPermissionPrompter.ask(request)
    }

    static func icon(running: Bool = true) -> NSImage? {
        FugueMarkIcon.menuBarImage(running: running)
    }

    private func render(_ status: ServerMonitor.Status) {
        statusItem?.button?.image = Self.icon(running: status.running)
        statusItem?.button?.toolTip = status.running ? SL("Fugue Server is running") : SL("Fugue Server is stopped")
        considerCatchUp(status)
        considerOutdatedHolders(status)
    }

    // MARK: Outdated PTY holders

    /// A server whose terminals run in holders of older holder code: once per server start, the
    /// holders hand their programs over to current ones, silently (nothing ends). Those that
    /// cannot stay as they are, and the menu offers to restart them (`restartOutdatedTerminals`).
    private func considerOutdatedHolders(_ status: ServerMonitor.Status) {
        guard status.running, ServerHolders.handsOverOutdatedHolders(status.info, handedOverStart: handedOverHoldersOf),
              !working, !handingOverHolders else { return }
        handedOverHoldersOf = status.info?.started_at_ms
        handingOverHolders = true
        let server = server
        Task {
            let report = await ServerRestart.handOverOutdatedHolders(server)
            NSLog("[Fugue Server] outdated holders handed over: %@, not: %@",
                  (report?.done ?? []).joined(separator: ","), (report?.notHandedOver ?? []).joined(separator: ","))
            handingOverHolders = false
            monitor.refresh()
        }
    }

    /// Outdated holders that are still there after their handover was tried for this server.
    private var outdatedHoldersLeft: [String] {
        guard monitor.status.running, !handingOverHolders else { return [] }
        return ServerHolders.outdatedAfterHandover(monitor.status.info, handedOverStart: handedOverHoldersOf)
    }

    /// "Restart Outdated Terminals (N)…": the holders that can hand over do so first; the rest
    /// start again in fresh holders once the user agrees that their programs end, agent
    /// conversations reopen and the scrollback is lost.
    @objc func restartOutdatedTerminals(_ sender: Any?) {
        guard !working else { return }
        working = true
        let server = server
        Task {
            await ServerRestart.handOverOutdatedHolders(server)
            let left = await server.fetchInfo()?.outdatedHolderBlocks ?? []
            if !left.isEmpty, HolderRespawnConfirmation.ask(count: left.count) {
                let report = await ServerRestart.respawnHolders(server, blocks: left)
                NSLog("[Fugue Server] outdated terminals restarted: %@, not: %@",
                      (report?.done ?? []).joined(separator: ","), (report?.failed ?? []).joined(separator: ","))
            }
            working = false
            monitor.refresh()
        }
    }

    // MARK: After an update

    /// The running server against the install on disk, on every reading of it. A server behind
    /// the install is restarted at once only when that ends nothing and nobody else decides (no
    /// terminal at all, or terminals that survive the restart in their PTY holders; no Terminal
    /// app running); otherwise the menu shows the update and the user starts it. A server of
    /// another install is only named.
    private func considerCatchUp(_ status: ServerMonitor.Status) {
        guard status.running, let info = status.info, let app = fugueApp else {
            catchUp = .nothing
            silentRestartReadings = 0
            return
        }
        let freshness = info.freshness(against: app)
        var tried = false
        if case .stale(_, let installed) = freshness { tried = silentRestartsTried.contains(installed.revision ?? "") }
        // Whether an agent is mid-turn matters only for a stale server that keeps its terminals:
        // read for the next reading (three in a row are needed anyway), and again by
        // `ServerRestart.update` right before it restarts anything.
        if freshness.isStale, info.terminalsSurviveRestart, info.block_count != 0 { readAgentsMidTurn() } else { agentsMidTurn = nil }
        catchUp = ServerCatchUp.action(
            for: .helper, freshness: freshness, blockCount: info.block_count,
            terminalAppRunning: freshness.isStale && FugueInstall.terminalAppIsRunning(of: app),
            silentRestartTried: tried, terminalsSurviveRestart: info.terminalsSurviveRestart, agentsMidTurn: agentsMidTurn)
        guard catchUp == .restartSilently, case .stale(_, let installed) = freshness else {
            silentRestartReadings = 0
            return
        }
        silentRestartReadings += 1
        guard silentRestartReadings >= Self.silentRestartSettle, !working else { return }
        silentRestartReadings = 0
        silentRestartsTried.insert(installed.revision ?? "")
        working = true
        let server = server
        Task {
            // Read again right before stopping: it stops nothing if a terminal was opened (unless
            // the terminals survive the restart, which then keeps them) or another program
            // already restarted the server.
            let outcome = await ServerRestart.update(server, toInstall: app, onlyWithoutTerminals: true)
            NSLog("[Fugue Server] update nobody was asked about: %@", String(describing: outcome))
            // An agent started a turn just then: tried again at a later reading.
            if case .waitsForAgents = outcome { silentRestartsTried.remove(installed.revision ?? "") }
            working = false
            monitor.refresh()
            if outcome.replacedServer { reconnectSettings() }
        }
    }

    private func readAgentsMidTurn() {
        guard !readingAgents else { return }
        readingAgents = true
        let server = server
        Task {
            agentsMidTurn = ServerHolders.agentsMidTurn(await server.busyTerminals())
            readingAgents = false
        }
    }

    /// An update replaced this helper's bundle: it reopens itself (same bundle, the server it
    /// was started for) and quits. Nothing ends with it: the server keeps running. Not while its
    /// Settings window is open; then when that closes.
    private func checkOwnBundle() {
        let reading = ReplacedBundleWatch.reading()
        bundleWatch.note(reading.build, executablePresent: reading.executablePresent)
        reopenIfReplaced()
    }

    private func reopenIfReplaced() {
        // The integrated menu updates with the server. Quitting it here would also
        // end a live server before the usual terminal handoff.
        guard !integrated else { return }
        guard SelfReopenPolicy.helperReopensNow(replaced: bundleWatch.isReplaced, settingsWindowOpen: settingsWindow != nil,
                                                working: working) else { return }
        let command = AppRelaunch.command(bundle: Bundle.main.bundleURL,
                                          arguments: FugueServerHelper.reopenArguments(from: CommandLine.arguments),
                                          waitingFor: getpid(), activate: false)
        guard command.spawn() else { return }
        NSLog("[Fugue Server] reopening after an update (build %@)", bundleWatch.replacedBy ?? "?")
        NSApp.terminate(nil)
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let status = monitor.status
        let summary = ServerStatusSummary(running: status.running, info: status.info)
        // A waiting server update, or a server of another install, first.
        switch status.running ? catchUp : .nothing {
        case .offer(let running, let installed, _):
            menu.addItem(note(ServerCatchUp.waitingLine(running: running, installed: installed), id: "serverUpdateWaiting"))
            let update = item(SL("Update Server…"), #selector(updateServer(_:)), enabled: !working)
            update.identifier = NSUserInterfaceItemIdentifier("updateServer")
            menu.addItem(update)
            menu.addItem(.separator())
        case .foreign(let executable):
            menu.addItem(note(ServerCatchUp.foreignLine(executable: executable), id: "serverFromAnotherInstall"))
            menu.addItem(.separator())
        case .nothing, .restartSilently, .waiting:
            break
        }
        // An update of Fugue itself that the headless updater found while the Terminal is
        // closed ("Fugue x.y is available" / "Install Update"); nothing while the Terminal runs.
        let appUpdate = HelperUpdateChecker.shared.menuItems()
        if !appUpdate.isEmpty {
            appUpdate.forEach(menu.addItem)
            menu.addItem(.separator())
        }
        let header = NSMenuItem(title: summary.headline, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())
        if status.running {
            menu.addItem(item(SL("Restart Server…"), #selector(restartServer(_:)), enabled: !working))
            menu.addItem(item(SL("Stop Server…"), #selector(stopServer(_:)), enabled: !working))
            let outdated = outdatedHoldersLeft
            if !outdated.isEmpty {
                let respawn = item(HolderRespawnConfirmation.menuTitle(count: outdated.count),
                                   #selector(restartOutdatedTerminals(_:)), enabled: !working)
                respawn.identifier = NSUserInterfaceItemIdentifier("restartOutdatedTerminals")
                menu.addItem(respawn)
            }
        } else {
            menu.addItem(item(SL("Start Server"), #selector(startServer(_:)), enabled: !working && serverBinary != nil))
        }
        menu.addItem(.separator())
        menu.addItem(pairingItem(summary, menu: menu))
        menu.addItem(.separator())
        menu.addItem(item(SL("Settings…"), #selector(showSettings(_:)), key: ","))
        if fugueApp != nil {
            menu.addItem(item(SL("Open Fugue"), #selector(openFugue(_:))))
        }
        if let app = fugueApp, FugueInstall.deckApp(in: app) != nil {
            menu.addItem(item(SL("Open Fugue Agents"), #selector(openDeck(_:))))
        }
        if status.running {
            menu.addItem(item(SL("Show Server Log"), #selector(showLog(_:))))
        }
        menu.addItem(.separator())
        let login = item(SL("Open at Login"), #selector(toggleLoginItem(_:)))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        // Quits this helper only: the server keeps running, and the Terminal starts the helper
        // again when it next connects to the server (FugueServerHelper.ensureRunning).
        let quit = item(SL("Quit"), #selector(quit(_:)), key: "q")
        quit.toolTip = SL("Quits this menu bar icon. Fugue Server keeps running, and the icon comes back the next time Fugue opens.")
        menu.addItem(quit)
    }

    /// "Pair Mobile Device": the QR code a phone scans, or why there is none and the fixes.
    private func pairingItem(_ summary: ServerStatusSummary, menu: NSMenu) -> NSMenuItem {
        let row = MobilePairingMenuRow(
            pairing: summary.pairing,
            feishuLine: summary.feishuLine,
            onOpen: { [weak self, weak menu] in
                menu?.cancelTracking()
                self?.openMobileWeb(nil)
            },
            onCopy: { [weak self] in self?.copyMobileURL(nil) },
            onAllowLAN: { [weak self, weak menu] in
                menu?.cancelTracking()
                self?.allowLANAccess(nil)
            },
            onSetUpRelay: { [weak self, weak menu] in
                menu?.cancelTracking()
                self?.showSettings(page: .remoteHosts)
            }
        )
        let host = NSHostingView(rootView: row)
        host.frame = NSRect(x: 0, y: 0, width: MobilePairingMenuRow.width, height: 34)
        let height = max(34, ceil(host.fittingSize.height))
        host.frame = NSRect(x: 0, y: 0, width: MobilePairingMenuRow.width, height: height)
        let item = NSMenuItem()
        item.view = host
        item.identifier = NSUserInterfaceItemIdentifier("pairMobileDevice")
        return item
    }

    /// A line that only says something.
    private func note(_ title: String, id: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        item.identifier = NSUserInterfaceItemIdentifier(id)
        return item
    }

    private func item(_ title: String, _ action: Selector, key: String = "", enabled: Bool = true) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        item.isEnabled = enabled
        return item
    }

    // MARK: Starting and stopping

    private var serverBinary: String? {
        if let env = ProcessInfo.processInfo.environment["FUGUE_SERVER_BIN"], FileManager.default.isExecutableFile(atPath: env) { return env }
        return fugueApp.flatMap(FugueInstall.serverBinary(in:))
    }

    @objc func startServer(_ sender: Any?) { start(binary: serverBinary) }

    private func start(binary: String?) {
        guard let binary, !working else { return }
        working = true
        let server = server
        let shell = fugueApp.flatMap(FugueInstall.shellIntegrationDirectory(in:))
        Task.detached {
            let ok = server.start(binary: binary, shellIntegrationDirectory: shell)
            await MainActor.run {
                self.working = false
                self.monitor.refresh()
                if ok { self.reconnectSettings() }
            }
        }
    }

    @objc func stopServer(_ sender: Any?) { stop(.stop) }
    @objc func restartServer(_ sender: Any?) { stop(.restart) }

    /// "Update Server…": the same restart, to become the server the install carries (its
    /// binary, whatever `FUGUE_SERVER_BIN` says). A server whose terminals survive it keeps them
    /// running; otherwise, with the Terminal app running the sessions come back (it saves them as
    /// the server stops and restores them), and the confirmation says which.
    @objc func updateServer(_ sender: Any?) {
        stop(.update(terminalAppRunning: FugueInstall.terminalAppIsRunning(of: fugueApp)))
    }

    /// The binary a restart for `purpose` starts.
    private func binary(for purpose: ServerStopConfirmation.Purpose) -> String? {
        switch purpose {
        case .stop: return nil
        case .restart: return serverBinary
        case .update: return fugueApp.flatMap(FugueInstall.serverBinary(in:)) ?? serverBinary
        }
    }

    /// Restart and Update of a server whose terminals run in PTY holders keep them running
    /// (`ServerRestart.restart`) and ask nothing. Stopping, and restarting any other server, ends
    /// every terminal the server runs: ask first, naming the agents still working, waiting or
    /// holding an unseen reply (`server.busy_terminals`).
    private func stop(_ purpose: ServerStopConfirmation.Purpose) {
        guard !working else { return }
        working = true
        Task {
            var context = await server.stopContext()
            if purpose != .stop, context.terminalsSurviveRestart, let binary = binary(for: purpose) {
                let shell = fugueApp.flatMap(FugueInstall.shellIntegrationDirectory(in:))
                let outcome = await ServerRestart.restart(server, binary: binary, shellIntegrationDirectory: shell)
                NSLog("[Fugue Server] restart keeping the terminals: %@", String(describing: outcome))
                if outcome.replacedServer || !server.isRunning() {
                    working = false
                    monitor.refresh()
                    reconnectSettings()
                    return
                }
                // It would not hand its terminals over (one was started outside a holder
                // meanwhile): restarting it now ends them, which is asked about as before.
                context = await server.stopContext()
                context.terminalsSurviveRestart = false
            }
            if ServerStopConfirmation.needed(purpose, context: context) {
                guard ServerStopConfirmation.ask(purpose, busy: context.busy, terminalsSurviveRestart: context.terminalsSurviveRestart) else {
                    working = false
                    reopenIfReplaced()
                    return
                }
            }
            if integrated {
                if purpose == .stop {
                    // Keep a stopped menu available for Start Server. It will yield
                    // to the next integrated process when that process starts.
                    let args = FugueServerHelper.reopenArguments(from: CommandLine.arguments)
                    let reopen = AppRelaunch.command(bundle: Bundle.main.bundleURL, arguments: args,
                                                     waitingFor: getpid(), activate: false)
                    if reopen.spawn() { _ = await server.callOnce("server.shutdown", timeout: 4) }
                } else {
                    _ = await server.callOnce("server.restart", params: ["keep_terminals": false, "relaunch": true], timeout: 4)
                }
                working = false
                return
            }
            // The server may close the connection before it answers: its socket going is the answer.
            _ = await server.callOnce("server.shutdown", timeout: 4)
            let server = server
            _ = await Task.detached { server.waitUntilStopped() }.value
            working = false
            monitor.refresh()
            switch purpose {
            case .stop: reopenIfReplaced()
            case .restart, .update: start(binary: binary(for: purpose))
            }
        }
    }

    // MARK: Settings

    @objc func showSettingsRequested(_ notification: Notification) {
        let name = notification.userInfo?["page"] as? String
        showSettings(page: name.flatMap(ServerSettingsPage.named), target: name.flatMap { ServerSettingsPage.legacyTargets[$0] })
    }

    @objc func showSettings(_ sender: Any?) { showSettings(page: nil) }

    /// Shows the Server Settings window, at `page` when one is named. It is the Terminal's
    /// Settings window (FugueSettingsUI): same size, toolbar, sidebar with search and pages.
    func showSettings(page: ServerSettingsPage?, target: String? = nil) {
        if let window = settingsWindow {
            NSApp.activate(ignoringOtherApps: true)
            window.show(page: page, target: target, center: false)
            reconnectSettings()
            return
        }
        let cli = fugueApp.flatMap(FugueInstall.cliPath(in:))
        let store = ServerSettingsStore(localServer: server, options: .init(
            integrationCLIPath: cli, botAvatarPath: ServerSettingsStore.Options.terminalBotAvatarPath))
        settingsStore = store
        let window = ServerSettingsWindowController(store: store, page: page ?? .server, windowTitle: SL("Fugue Server Settings"))
        window.onClose = { [weak self] in self?.settingsWindowClosed() }
        settingsWindow = window
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window.show(page: target == nil ? nil : page, target: target, center: true)
    }

    private func reconnectSettings() {
        guard let store = settingsStore, store.connection != .connected else { return }
        Task { await store.start() }
    }

    private func settingsWindowClosed() {
        settingsStore?.stop()
        settingsStore = nil
        settingsWindow = nil
        NSApp.setActivationPolicy(.accessory)
        // An update that arrived while the window was open.
        reopenIfReplaced()
    }

    // MARK: Pairing

    /// Fugue Mobile Web in this Mac's browser (the server's own address).
    @objc func openMobileWeb(_ sender: Any?) {
        guard let raw = monitor.status.info?.mobile_url, let url = URL(string: raw) else { return }
        NSWorkspace.shared.open(url)
    }

    /// The address a phone opens (relay or LAN); this Mac's own when there is none.
    @objc func copyMobileURL(_ sender: Any?) {
        guard let info = monitor.status.info,
              let raw = MobilePairingState(pairing: info.mobile_pairing, relayState: info.relay_state).url ?? info.mobile_url else { return }
        copy(raw)
    }

    /// Lets the server listen on every interface (`allow_lan`) so a phone on this network can
    /// pair; its token still guards it.
    @objc func allowLANAccess(_ sender: Any?) {
        Task {
            let store = ServerSettingsStore(localServer: server, options: .init(loadsEverythingOnStart: false))
            await store.start()
            await store.setServerConfig(["allow_lan": true])
            store.stop()
            // The listener moves asynchronously: read the status again once it has.
            try? await Task.sleep(nanoseconds: 500_000_000)
            monitor.refresh()
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: Other apps

    @objc func openFugue(_ sender: Any?) {
        guard let app = fugueApp else { return }
        NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
    }

    @objc func openDeck(_ sender: Any?) {
        guard let deck = fugueApp.flatMap(FugueInstall.deckApp(in:)) else { return }
        NSWorkspace.shared.openApplication(at: deck, configuration: NSWorkspace.OpenConfiguration())
    }

    @objc func showLog(_ sender: Any?) {
        let log = URL(fileURLWithPath: server.logPath)
        if FileManager.default.fileExists(atPath: log.path) {
            NSWorkspace.shared.open(log)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([log.deletingLastPathComponent()])
        }
    }

    @objc func toggleLoginItem(_ sender: Any?) {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            let alert = NSAlert(error: error)
            alert.runModal()
        }
    }

    /// The menu bar icon goes; the server keeps running. It comes back when an app starts the
    /// server again, or at login.
    @objc func quit(_ sender: Any?) {
        if integrated {
            settingsWindow?.window.performClose(nil)
            statusItem?.isVisible = false
        } else {
            NSApp.terminate(nil)
        }
    }
}

/// Whether this Mac's server answers, polled every few seconds for the icon and the menu.
@MainActor
final class ServerMonitor {
    struct Status {
        var running = false
        var info: ServerInfoDTO?
    }

    let server: LocalFugueServer
    private(set) var status = Status()
    private let onChange: (Status) -> Void
    private var timer: Timer?

    init(server: LocalFugueServer, onChange: @escaping (Status) -> Void) {
        self.server = server
        self.onChange = onChange
    }

    func start() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func refresh() {
        let server = server
        Task {
            let running = await Task.detached { server.isRunning() }.value
            var info: ServerInfoDTO?
            if running {
                let client = ServerSettingsSocketClient(endpoint: .unixSocket(server.socketPath))
                if (try? await client.connect()) != nil, let data = try? await client.call("server.info", params: [:], timeout: 2) {
                    info = try? JSONDecoder().decode(ServerInfoDTO.self, from: data)
                }
                client.close()
            }
            status = Status(running: running, info: info)
            onChange(status)
        }
    }
}
