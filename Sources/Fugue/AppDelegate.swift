import AppKit
import Darwin
import SwiftUI
import Combine
import FugueFoundation
import FugueCodingAgents
import UserNotifications
import FugueControlProtocol

struct AppWindowContext {
    var key: NSWindow?
    var main: NSWindow?
    var modal: NSWindow?
}

/// Installing the main menu drops a later duplicate key equivalent. Both items show
/// ⇧⌘G on both Go to Directory and Find Previous; the shortcut layer resolves
/// which one a press performs by context, so this item keeps its key.
final class SharedKeyMenuItem: NSMenuItem {
    var sharedKeyEquivalent = ""
    override var keyEquivalent: String {
        get { let value = super.keyEquivalent; return value.isEmpty ? sharedKeyEquivalent : value }
        set { super.keyEquivalent = newValue; sharedKeyEquivalent = newValue }
    }
}
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    var windows: [WorkspaceWindow] = []
    lazy var sessionRegistry: AppSessionRegistry = AppSessionRegistry(
        windowsProvider: { [weak self] in self?.windows ?? [] },
        feishuBridgeProvider: { [weak self] in self?.feishuBridge },
        openNewWindowHandler: { [weak self] in self?.newWindow(nil) }
    )
    private lazy var menuController = AppMenuController(delegate: self)
    var allLiveModels: [WorkspaceModel] { sessionRegistry.allLiveModels }
    var frontWorkspaceModel: WorkspaceModel? {
        let ordered = (NSApp?.orderedWindows ?? []).compactMap { $0 as? WorkspaceWindow }
        if let keyOrFront = ordered.first(where: { !$0.model.isClosed }) {
            return keyOrFront.model
        }
        return windows.first(where: { !$0.model.isClosed })?.model
    }
    func hostWindow(for model: WorkspaceModel) -> WorkspaceWindow? {
        sessionRegistry.hostWindow(for: model)
    }
    var shutdowns = PTYShutdown.shared
    var replyToTermination: (NSApplication, Bool) -> Void = { app, allow in app.reply(toApplicationShouldTerminate: allow) }
    var shutdownFinalizationDeadline: TimeInterval = 1.5
    var feishuShutdownFinalizer: (@MainActor () async -> Void)?
    private(set) var terminationPending = false
    /// The "Fugue Server is not running" alert is up (Release builds): one at a time.
    var serverUnavailableAlertShown = false
    private var shutdownFinalizationPending = false
    /// Asked before quitting while programs are busy; false keeps Fugue running.
    var confirmQuit: ([BusyProgram]) -> Bool = QuitConfirmation.ask
    /// Tests answer the Stop/Restart Server question here instead of a modal alert.
    var confirmServerStopOverride: ((_ restart: Bool, _ detail: String) -> Bool)?
    /// From the Terminal's own Stop or Restart Server until the server is gone: its terminals count as
    /// ended for a save (`panesWhoseServerWentAway`) while it closes them.
    var localServerStopping = false
    /// From the Terminal's own restart of a server whose terminals survive it (Restart Server, an
    /// update) until the next server answers: the Terminal starts that server itself and its
    /// windows reattach in place (`ServerComeback` leaves the connection's loss to it).
    var localServerRestarting = false
    /// Catching up with the install after an update (`AppDelegate+InstallCatchUp.swift`).
    let catchUp = InstallCatchUpSupport()
    /// Schedules an action on the main `RunLoop` in `.default` mode rather than `DispatchQueue.main`.
    ///
    /// Why not `DispatchQueue.main.async` or `Task { @MainActor }`:
    /// `DispatchQueue.main` is a serial, non-reentrant queue drained by `_dispatch_main_queue_drain`.
    /// Entering a nested AppKit event loop (`NSAlert.runModal()` or `NSApp.terminate(nil)` waiting on
    /// `.terminateLater`) from inside a main-queue block prevents that nested loop from servicing any
    /// other main-queue blocks or `@MainActor` tasks: the modal alert stalls background work, and
    /// `.terminateLater` permanently deadlocks because both the `@MainActor` Feishu shutdown finalizer
    /// and the `DispatchQueue.main.asyncAfter` deadline can never run to call
    /// `reply(toApplicationShouldTerminate:)`.
    ///
    /// `RunLoop.main.perform(inModes: [.default])` executes from CoreFoundation's run loop
    /// (`__CFRunLoopDoBlocks`), outside `_dispatch_main_queue_drain`, so nested modal and termination
    /// loops continue servicing `DispatchQueue.main` and `@MainActor`.
    static func defaultScheduleOnMainRunLoop(_ action: @escaping () -> Void) {
        RunLoop.main.perform(inModes: [.default]) {
            action()
        }
    }

    /// Schedules `NSApplication.terminate(_:)` via run-loop delayed perform (`perform(_:with:afterDelay: 0)`),
    /// ensuring termination starts from a top-level run-loop timer callback rather than inside a serial
    /// main-queue block so `.terminateLater` finalizers and deadlines can still execute on `DispatchQueue.main`.
    static func defaultTerminateApplication(_ target: NSObject) {
        if Thread.isMainThread {
            target.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0)
        } else {
            RunLoop.main.perform(inModes: [.default]) {
                target.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0)
            }
        }
    }

    /// Overrides main-run-loop scheduling for the last-window-closed prompt and quit trigger (for tests).
    var scheduleOnMainRunLoop: (@escaping () -> Void) -> Void = AppDelegate.defaultScheduleOnMainRunLoop
    /// Overrides the active scheduled task count read on last-window-close (for tests).
    var activeScheduledTaskCountProvider: (() -> Int)?
    /// Overrides the modal alert asked when closing the last window with active scheduled tasks.
    var confirmLastWindowClosed: ((Int) -> LastWindowClosedPromptOutcome)?
    /// Overrides termination when the user chooses Quit in the last-window-closed alert.
    var terminateAfterLastWindowClosed: () -> Void = {
        guard let app = NSApp else { return }
        AppDelegate.defaultTerminateApplication(app)
    }
    private var lastWindowClosedPromptPending = false
    /// When another client last closed the session of Fugue's last window: Fugue keeps running.
    private var serverClosedLastWindowAt: Date?
    func keepRunningAfterServerClosedLastWindow() { serverClosedLastWindowAt = Date() }
    /// Set by a quit that must not stop to ask: the debug channel ending its own process.
    var quitsWithoutAsking = false
    #if DEBUG
    private var debugControl: DebugControlServer?
    private var debugDefaults: UserDefaults?
    private var debugSuite: String?
    var debugPreferencesScope: String? { debugSuite }
    /// The debug channel's own preferences, `$TMPDIR/fugue-debug-defaults/fugue-debug-<UUID>`. A suite
    /// named by an absolute path is stored at that path: a bare name would leave a plist in
    /// ~/Library/Preferences for every launch, since cfprefsd writes the emptied suite again after
    /// quit. Files there older than a day, from earlier launches, are deleted.
    static func throwawayDebugSuite() -> String {
        let fileManager = FileManager.default
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("fugue-debug-defaults")
        try? fileManager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let dayAgo = Date().addingTimeInterval(-86_400)
        for file in (try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        where file.lastPathComponent.hasPrefix("fugue-debug-") && file.pathExtension == "plist" {
            if let modified = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, modified < dayAgo {
                try? fileManager.removeItem(at: file)
            }
        }
        return folder.appendingPathComponent("fugue-debug-" + UUID().uuidString).path
    }
    var debugExecutionMode: DebugExecutionMode = .interactive
    var debugBackground: Bool { debugExecutionMode == .background }
    #endif
    private(set) var shortcutController: ShortcutController?
    private var shortcutMonitor: Any?
    private var nativeNotifications:NativeNotifications?
    private var localControl:LocalControlServer?
    var agentIntegrations:AgentIntegrationController?
    private(set) var feishuBridge:FeishuBridgeCoordinator?
    var stateDirectory:URL?
    @MainActor func prepareFeishuBridge(start: Bool = false) {
        let bridge = FeishuBridgeCoordinator(defaults: preferredDefaults()) { [weak self] in
            self?.allLiveModels ?? []
        }
        bridge.ownerPairingConfirmation = { request in
            FeishuOwnerPairingPrompt.confirm(request)
        }
        bridge.sessionCreator = { [weak self] directory, sessionName in
            guard let self, !self.terminationPending else { return nil }
            if let anchor = self.frontWorkspaceModel ?? self.allLiveModels.first {
                return anchor.createSession(name: sessionName, cwd: directory, select: true)
            }
            return self.createWorkspaceWindow(directory: directory, workspaceName: sessionName)?.model
        }
        bridge.scopedSessionCreator = { [weak self] anchorSession, directory, sessionName in
            guard let self, !self.terminationPending else { return nil }
            if let anchorSession, !anchorSession.isClosed {
                return anchorSession.createSession(name: sessionName, cwd: directory, select: true)
            }
            if let anchor = self.frontWorkspaceModel ?? self.allLiveModels.first {
                return anchor.createSession(name: sessionName, cwd: directory, select: true)
            }
            return self.createWorkspaceWindow(directory: directory, workspaceName: sessionName)?.model
        }
        bridge.backgroundSessionCreator = { [weak self] directory, sessionName in
            guard let self, !self.terminationPending else { return nil }
            if let anchor = self.frontWorkspaceModel ?? self.allLiveModels.first {
                return anchor.createSession(name: sessionName, cwd: directory, select: false)
            }
            return self.createWorkspaceWindow(directory: directory, workspaceName: sessionName, focus: false)?.model
        }
        bridge.windowCreator = { [weak self] directory, sessionName in
            guard let self, !self.terminationPending else { return nil }
            return self.createWorkspaceWindow(directory: directory, workspaceName: sessionName)?.model
        }
        feishuBridge = bridge
        if start {
            bridge.startIfEnabled()
        }
    }
    @MainActor func startFeishuBridgeIfEnabled() {
        feishuBridge?.startIfEnabled()
    }
    private func prepareAgentIntegrations() {
        guard Bundle.main.bundleURL.pathExtension=="app"else{return}
        var root=stateDirectory ?? FugueStateDirectory.effectiveHomeDirectoryURL(),project=false
        #if DEBUG
        if stateDirectory==nil,let flag=CommandLine.arguments.firstIndex(of:"--debug-socket"),CommandLine.arguments.indices.contains(flag+1){root=URL(fileURLWithPath:CommandLine.arguments[flag+1]).deletingLastPathComponent();project=true}
        #endif
        agentIntegrations=AgentIntegrationController(AgentIntegrationContext(root:root,project:project,cli:Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/bin/fugue")))
    }
    /// Starts the local command channel and hands new terminals its environment (`FUGUE_SOCKET`, `FUGUE_CLI`
    /// and the `PATH` entry of the `fugue` command). The channel is always on: Settings › Integrations had a
    /// switch for it, stored as the default `localControlEnabled`, which is no longer read, so the channel
    /// also runs for a user who had turned it off.
    func prepareLocalControl() {
        let arguments=CommandLine.arguments
        let override:String?
        if let fixed=localControlSocketOverride{override=fixed}
        else if let flag=arguments.firstIndex(of:"--control-socket"),arguments.indices.contains(flag+1){override=arguments[flag+1]}
        else if let stateDir=stateDirectory{override=stateDir.appendingPathComponent("control.sock").path}
        else if let flag=arguments.firstIndex(of:"--debug-socket"),arguments.indices.contains(flag+1){override=URL(fileURLWithPath:arguments[flag+1]).deletingLastPathComponent().appendingPathComponent("local.sock").path}
        else{override=nil}
        do {
            let control=try LocalControlServer.start(delegate:self,override:override);localControl=control
            var environment=[FugueEnvironment.socket:control.path]
            if let stateDir=stateDirectory{environment[FugueEnvironment.stateDir]=stateDir.path}
            if Bundle.main.bundleURL.pathExtension=="app" {
                let helper=Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/bin/fugue").path
                if FileManager.default.isExecutableFile(atPath:helper){environment[FugueEnvironment.cli]=helper;environment["PATH"]=URL(fileURLWithPath:helper).deletingLastPathComponent().path+":"+(ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin")}
            }
            TerminalPane.controlEnvironment=environment
        }catch{fputs("Local control: "+error.localizedDescription+"\n",stderr)}
    }
    /// Closes the channel and stops handing terminals its environment: the app is quitting.
    func stopLocalControl() {
        localControl?.stop(); localControl = nil; TerminalPane.controlEnvironment = [:]
    }
    var localControlPath: String? { localControl?.path }
    /// A socket path for tests, which must not publish themselves in the shared control directory.
    var localControlSocketOverride: String?
    private let activityAudio=ProgramActivityAudio()
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    var preferencesOverride: UserDefaults?
    var configurationURLOverride:URL?
    var loadStartupConfiguration=false
    deinit {
        memoryPressureSource?.cancel()
        if let shortcutMonitor { NSEvent.removeMonitor(shortcutMonitor) }
    }
    private func prepareMemoryPressureHandler() {
        guard memoryPressureSource == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            self?.handleMemoryPressure()
        }
        memoryPressureSource = source
        source.resume()
    }
    private func releaseBackgroundPaneRenderStates(includeVisible: Bool) {
        for model in allLiveModels where !model.isClosed {
            for pane in model.panes.values where !pane.isClosed {
                if includeVisible || pane.isPaneHiddenOrBackground {
                    pane.releaseRenderState()
                }
            }
        }
    }
    private func handleMemoryPressure() {
        TerminalGlyphShaper.shared.clearCache()
        TerminalMetalPipelineCache.shared.glyphAtlas()?.trimForMemoryPressure()
        AgentTranscriptTailReader.shared.trimToRecent(maxCount: 8)
        AntigravityConversationErrorReader.shared.clear()
        ProgramIconCatalog.clearCache()
        releaseBackgroundPaneRenderStates(includeVisible: false)
        for window in windows where window.isMiniaturized || !window.occlusionState.contains(.visible) {
            window.cursorEffectOverlay.stopAnimation(clearDrawable: false)
        }
        TerminalView.scheduleMallocPressureRelief(force: true)
    }
    func applicationDidResignActive(_ notification: Notification) {
        let allHiddenOrOccluded = !windows.isEmpty && windows.allSatisfy {
            $0.isMiniaturized || !$0.occlusionState.contains(.visible)
        }
        if allHiddenOrOccluded {
            TerminalGlyphShaper.shared.clearCache()
            TerminalMetalPipelineCache.shared.glyphAtlas()?.trimForMemoryPressure()
            AgentTranscriptTailReader.shared.trimToRecent(maxCount: 12)
            AntigravityConversationErrorReader.shared.clear()
            ProgramIconCatalog.clearCache()
            releaseBackgroundPaneRenderStates(includeVisible: true)
        } else {
            AgentTranscriptTailReader.shared.trimToRecent(maxCount: 16)
            releaseBackgroundPaneRenderStates(includeVisible: false)
        }
        TerminalView.scheduleMallocPressureRelief()
    }
    private func prepareNotifications() {
        guard Bundle.main.bundleURL.pathExtension=="app"else{return}
        let delivery=NativeNotifications(center:.current());nativeNotifications=delivery
        delivery.onAuthorizationChanged={ [weak self]value in self?.allLiveModels.forEach{if !$0.isClosed{$0.notificationAuthorization=value}} }
    }
    private func connectNotifications(model: WorkspaceModel) {
        model.notificationAuthorization=nativeNotifications?.authorization ?? .unknown
        // A session shown in two mirror windows notifies and sounds once, from the model the app speaks for.
        model.onSystemNotification={ [weak self,weak model]value in guard let self,let model,!self.terminationPending,!model.isMirrorReplica else{return};self.nativeNotifications?.submit(value,model:model) }
        model.onProgramSound={ [weak self,weak model]choice in guard let self,self.nativeNotifications != nil,!self.terminationPending,let model,!model.isClosed,!model.isMirrorReplica else{return};self.activityAudio.play(choice) }
        model.onNotificationStateChanged={ [weak self]in self?.refreshActivityBadge() }
        model.onRequestNotificationAuthorization={ [weak self]in self?.nativeNotifications?.requestAuthorization() }
        model.onOpenNotificationSettings={ [weak self]in self?.nativeNotifications?.openSettings() }
    }
    private func refreshActivityBadge() {
        guard nativeNotifications != nil else{return}
        var records:Set<String>=[]
        for model in allLiveModels where !model.isClosed {
            for pane in model.panes.values where !pane.isClosed {
                if let activity=pane.serverActivity{
                    // Server activity: one per unread block; muted tabs never count.
                    if pane.activityUnread && !model.paneIsMuted(pane.id) && model.notifications.badges(activity.state){records.insert(pane.id.uuidString)}
                    continue
                }
                for status in pane.statuses.values where model.notifications.badges(status.state){records.insert(pane.id.uuidString+":"+status.id)}
            }
        }
        let count=records.count
        let label=count==0 ? nil:String(count)
        if NSApp.dockTile.badgeLabel != label{NSApp.dockTile.badgeLabel=label}
        nativeNotifications?.retireClosed()
    }
    static func resolveFrontActivationWindow(
        keyWindow: NSWindow?,
        modalWindow: NSWindow?,
        orderedWindows: [NSWindow],
        workspaceWindows: [WorkspaceWindow]
    ) -> NSWindow? {
        guard keyWindow == nil, modalWindow == nil else { return nil }
        let isEligibleWindow: (NSWindow) -> Bool = { window in
            guard window.isVisible, !window.isMiniaturized, window.canBecomeKey, window.attachedSheet == nil else {
                return false
            }
            if let panel = window as? NSPanel, panel.styleMask.contains(.nonactivatingPanel) {
                return false
            }
            if let workspace = window as? WorkspaceWindow {
                return !workspace.model.isClosed
            }
            return true
        }
        if let frontOrdered = orderedWindows.first(where: isEligibleWindow) {
            if let workspace = frontOrdered as? WorkspaceWindow,
               workspace.model.showSettings && workspace.model.settingsBlocksInput {
                if let settingsWindow = orderedWindows.compactMap({ $0 as? WorkspaceSettingsWindow }).first(where: {
                    $0.isVisible && !$0.isMiniaturized && $0.attachedSheet == nil && $0.workspaceModel === workspace.model
                }) {
                    return settingsWindow
                }
                return nil
            }
            return frontOrdered
        }
        return workspaceWindows.first(where: {
            $0.isVisible && !$0.isMiniaturized && $0.attachedSheet == nil && !$0.model.isClosed &&
            !($0.model.showSettings && $0.model.settingsBlocksInput)
        })
    }

    func applicationDidBecomeActive(_ notification:Notification){
        nativeNotifications?.refresh()
        func ensureKeyWorkspaceWindowIfNeeded() {
            guard !terminationPending, TerminalView.appIsActive() else { return }
            if let keyWindow = NSApp.keyWindow as? WorkspaceWindow, !keyWindow.model.isClosed {
                keyWindow.model.updateWindowActivity(active: true)
                return
            }
            guard let frontWindow = Self.resolveFrontActivationWindow(
                keyWindow: NSApp.keyWindow,
                modalWindow: NSApp.modalWindow,
                orderedWindows: NSApp.orderedWindows,
                workspaceWindows: windows
            ) else { return }
            frontWindow.makeKeyAndOrderFront(nil)
            if let workspaceWindow = frontWindow as? WorkspaceWindow {
                workspaceWindow.model.updateWindowActivity(active: true)
            }
        }
        ensureKeyWorkspaceWindowIfNeeded()
        DispatchQueue.main.async { [weak self] in
            guard self != nil else { return }
            ensureKeyWorkspaceWindowIfNeeded()
        }
    }
    func connectShortcuts(model: WorkspaceModel) {
        model.shortcutController = shortcutController
        model.onRecordedShortcut = { [weak self] event in self?.routeRecordedShortcut(event) ?? false }
    }
    func installShortcutRuntime(controller: ShortcutController, visibilityHotKey: GlobalVisibilityHotKey?, monitor: Any?) {
        self.shortcutController = controller
        self.visibilityHotKey = visibilityHotKey
        allLiveModels.forEach(connectShortcuts)
        if let shortcutMonitor { NSEvent.removeMonitor(shortcutMonitor) }
        shortcutMonitor = monitor
    }
    func filterShortcutEvent(_ event:NSEvent)->NSEvent? {
        guard event.type == .keyDown else{return event}
        if let recorder=windowContext().key?.firstResponder as?ShortcutRecordingClient {
            shortcutController?.cancelPrefix();recorder.recordShortcutEvent(event);return nil
        }
        return routeRecordedShortcut(event) ? nil:event
    }
    func routeRecordedShortcut(_ event: NSEvent) -> Bool {
        guard !terminationPending, let controller=shortcutController else{return false}
        let context=windowContext()
        if let terminal=context.key?.firstResponder as?TerminalView,terminal.hasMarkedText(){controller.cancelPrefix();return false}
        if let editor=context.key?.firstResponder as?NSTextView,editor.hasMarkedText(){controller.cancelPrefix();return false}
        guard !(context.key?.firstResponder is ShortcutRecordingClient), context.modal == nil, context.key?.sheetParent == nil, context.key?.attachedSheet == nil else{controller.cancelPrefix();return false}
        let owner=(context.key as?WorkspaceWindow) ?? (context.key as?WorkspaceSettingsWindow)?.workspaceModel?.window
        guard context.key == nil || owner != nil, owner == nil || windows.contains(where:{$0 === owner && !$0.model.isClosed}) else{controller.cancelPrefix();return false}
        return controller.handle(event,window:context.key?.windowNumber ?? 0,responder:context.key?.firstResponder)
    }
    func canDispatchRecordedShortcut(_ item:NSMenuItem)->Bool {
        guard let action=item.action else{return false}
        let context=windowContext()
        if action==#selector(copyConfigurationPath(_:)){return shortcutController?.configurationURL != nil && !terminationPending}
        if action==#selector(reloadConfiguration(_:)){return shortcutController?.configurationURL != nil && shortcutController?.configurationLoading==false && !terminationPending}
        if action==#selector(chooseTab(_:)) {
            guard let model=active else{return false}
            return item.tag == -1 ? !model.tabs.isEmpty:model.tabs.indices.contains(item.tag)
        }
        if [#selector(closePane(_:)),#selector(closeTab(_:)),#selector(closeSession(_:)),#selector(closeWindow(_:))].contains(action),let settings=context.key as?WorkspaceSettingsWindow {
            return !terminationPending && settings.workspaceModel?.isClosed==false
        }
        guard let target=NSApp.target(forAction:action,to:item.target,from:item)else{return false}
        if let validator=target as?NSMenuItemValidation,!validator.validateMenuItem(item){return false}
        if let validator=target as?NSUserInterfaceValidations,!validator.validateUserInterfaceItem(item){return false}
        return true
    }
    func dispatchRecordedShortcut(_ item:NSMenuItem)->Bool {
        guard canDispatchRecordedShortcut(item),let action=item.action else{return false}
        if [#selector(closePane(_:)),#selector(closeTab(_:)),#selector(closeSession(_:)),#selector(closeWindow(_:))].contains(action),let settings=windowContext().key as?WorkspaceSettingsWindow {
            settings.performClose(nil);return true
        }
        return NSApp.sendAction(action,to:item.target,from:item)
    }
    var windowContext: () -> AppWindowContext = { AppWindowContext(key: NSApp.keyWindow, main: NSApp.mainWindow, modal: NSApp.modalWindow) }
    var active: WorkspaceModel? {
        let context = windowContext()
        guard context.modal == nil, context.key?.sheetParent == nil,
              let window = (context.key as? WorkspaceWindow) ?? (context.main as? WorkspaceWindow),
              windows.contains(where: { $0 === window }), !window.model.isClosed,
              window.attachedSheet == nil else { return nil }
        return window.model
    }
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        menuController.validateMenuItem(menuItem)
    }
    @MainActor func applicationDidFinishLaunching(_ notification: Notification) {
        TerminalInstallPrompt.runIfNeeded()
        do {
            if let raw = try FugueStateDirectory.launchRawPath(
                arguments: CommandLine.arguments,
                environment: ProcessInfo.processInfo.environment,
                infoDictionary: Bundle.main.infoDictionary
            ) {
                let resolved = try FugueStateDirectory.resolve(rawPath: raw, create: true)
                stateDirectory = resolved
                if preferencesOverride == nil {
                    let suite = FugueStateDirectory.preferencesSuiteName(for: resolved)
                    LegacyPreferences.migrate(domain: suite)
                    preferencesOverride = UserDefaults(suiteName: suite)
                }
                if configurationURLOverride == nil {
                    configurationURLOverride = ShortcutController.configurationFile(in: resolved.appendingPathComponent("config"))
                }
            }
        } catch {
            fputs("State directory: \(error.localizedDescription)\n", stderr); exit(64)
        }
        #if DEBUG
        if CommandLine.arguments.contains("--debug-socket") {
            let suite = Self.throwawayDebugSuite()
            debugSuite = suite
            debugDefaults = UserDefaults(suiteName: suite)
            guard let flag = CommandLine.arguments.firstIndex(of: "--debug-socket"), CommandLine.arguments.indices.contains(flag + 1) else {
                fputs("--debug-socket requires a private socket path\n", stderr); exit(64)
            }
            do { debugControl = try DebugControlServer(path: CommandLine.arguments[flag + 1], delegate: self) }
            catch { fputs("Debug channel: \(error)\n", stderr); exit(64) }
        }
        #else
        if CommandLine.arguments.contains("--debug-socket") {
            fputs("The debug channel is unavailable in Release builds\n", stderr); exit(64)
        }
        #endif
        // What an earlier Fugue left in these defaults, before this launch writes anything: the
        // first launch with a server after an older Fugue shows what changed (`ServerModeIntroduction`).
        if preferencesOverride == nil { ServerModeIntroduction.captureLaunchFacts(defaults: preferredDefaults()) }
        loadStartupConfiguration=true
        let shellIntegrationDir = TerminalPane.shellIntegrationPath.map {
            URL(fileURLWithPath: $0).deletingLastPathComponent().path
        }
        // Start or connect to `fugue-server` FIRST so the menu bar status item shows
        // live "Fugue Server running" immediately on launch (matching the startup linkage).
        ServerRevealRequests.shared.start(delegate: self)
        ServerFocusRequests.shared.start(delegate: self)
        ServerStopNotice.shared.start(delegate: self)
        ServerComeback.shared.start(delegate: self)
        ServerSessionFollower.shared.start(delegate: self)
        FugueServerRuntime.onUnavailable = {
            DispatchQueue.main.async { (NSApp.delegate as? AppDelegate)?.presentServerUnavailable() }
        }
        _ = FugueServerRuntime.bootstrapIfAvailable(
            stateDirectory: stateDirectory,
            shellIntegrationDir: shellIntegrationDir
        )
        FugueServerMonitor.shared.startMonitoring()
        // "Fugue Agents.app" beside Fugue.app in Applications, for users an update brought it to
        // (and in place of the "Fugue Deck.app" launcher an older Fugue put there).
        DeckLauncherInstaller.runSoon(app: Bundle.main.bundleURL)
        let icons = AppIconController(defaults: preferredDefaults()); icons.delegate = self; icons.apply(); appIconController = icons
        prepareLocalControl()
        prepareAgentIntegrations()
        prepareMemoryPressureHandler()
        #if DEBUG
        if debugExecutionMode == .interactive{prepareNotifications()}
        #else
        prepareNotifications()
        #endif
        buildMenu()
        configureAppUpdater()
        connectInstallCatchUp()
        let arguments = CommandLine.arguments
        let launchDefaults = preferredDefaults()
        // A relaunch that had windows open brings them back, whatever a launch by hand shows.
        let showOnLaunch = launchDefaults.object(forKey: "showWindowOnLaunch") as? Bool ?? true
            || catchUp.launchStamp?.reopensWindows == true
        let forcedWindow = arguments.contains("--demo") || arguments.contains("--cwd") || arguments.contains("--debug-socket") || arguments.contains("--qa")
        sessionAutosave.save = { [weak self] in self?.autosaveSessions() }
        sessionAutosave.start()
        Self.runOrderedLaunchPhases(
            forcedWindow: forcedWindow,
            showOnLaunch: showOnLaunch,
            prepareBridge: { self.prepareFeishuBridge(start: false) },
            // Sessions saved for a server that went away come back first, then the live sessions
            // in `fugue-server`; the saved snapshot only without either (`reopenSessions`).
            restoreSavedSessions: { self.reopenSessionsAtLaunch() },
            openDefaultWindow: { self.newWindow(nil) },
            startBridge: { self.startFeishuBridgeIfEnabled() }
        )
        setupRemoteHostCallbacks()
        if !forcedWindow {
            RemoteHostManager.shared.connectSavedHostsOnLaunch()
        }
        #if DEBUG
        if debugExecutionMode != .interactive { return }
        #endif
        // A relaunch nobody asked for (`AppRelaunchStamp.activate`) stays behind what the user is doing.
        if (!windows.isEmpty || forcedWindow) && catchUp.launchStamp?.activate != false {
            NSApp.activate(ignoringOtherApps: true)
        }
        introduceServerModeOnce()
    }

    /// The first launch with a server after an older Fugue: once its windows are up and the server
    /// answers, a sheet on the first window says what changed (`ServerModeIntroduction`).
    @MainActor private func introduceServerModeOnce() {
        guard preferencesOverride == nil, FugueServerRuntime.shared?.isConnected == true else { return }
        let defaults = preferredDefaults()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            ServerModeIntroduction.presentIfNeeded(defaults: defaults, client: FugueServerRuntime.shared,
                                                  on: self.windows.first(where: { !$0.model.isClosed && $0.isVisible }),
                                                  openDeck: { [weak self] in self?.openFugueDeck(nil) })
            ServerModeIntroduction.noteServerBackedLaunch(defaults: defaults)
        }
    }

    /// Runs startup phases in deterministic order:
    /// 1. Instantiate/wire FeishuBridge (without starting WS/timers) so restored models receive it.
    /// 2. If a window should appear (`forcedWindow` or `showOnLaunch`), restore saved sessions or
    ///    open the default window so restored panes carry `restoredFromPaneID` and
    ///    `restoredAgentSessionKey`. When `showOnLaunch == false` and `!forcedWindow`, skip both
    ///    so Fugue stays silently in the background without consuming the saved session snapshot.
    /// 3. Start FeishuBridge polling/WebSocket integrations after startup windows/panes exist.
    @MainActor static func runOrderedLaunchPhases(
        forcedWindow: Bool,
        showOnLaunch: Bool,
        prepareBridge: () -> Void,
        restoreSavedSessions: () -> Bool,
        openDefaultWindow: () -> Void,
        startBridge: () -> Void
    ) {
        prepareBridge()
        if forcedWindow {
            openDefaultWindow()
        } else if showOnLaunch, !restoreSavedSessions() {
            openDefaultWindow()
        }
        startBridge()
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !flag else { return true }
        if !NSApp.windows.contains(where: { $0 is WorkspaceWindow && $0.isVisible }) {
            if !reopenSessions() { newWindow(nil) }
        }
        return true
    }
    /// Pure decision for closing the last visible window.
    static func lastWindowClosedDecision(
        keepRunning: Bool,
        activeScheduledTaskCount: Int
    ) -> LastWindowClosedDecision {
        if keepRunning {
            return .keepRunning
        }
        if activeScheduledTaskCount > 0 {
            return .askUser
        }
        return .terminate
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        if terminationPending || quitsWithoutAsking { return true }
        // The last window closed because another client closed its session (`ServerSessionFollower`).
        if let at = serverClosedLastWindowAt, Date().timeIntervalSince(at) < 2 { return false }
        // the "Menu bar only": the app stays in the menu bar after its last window closes.
        if MainActor.assumeIsolated({ appIconController?.visibility == .menuBar }) { return false }
        let defaults = preferredDefaults()
        let keepRunning = WorkspacePreferencesStore.keepRunningAfterLastWindowClosed(in: defaults)
        let activeTasks = currentActiveScheduledTaskCount()
        let decision = Self.lastWindowClosedDecision(
            keepRunning: keepRunning,
            activeScheduledTaskCount: activeTasks
        )
        switch decision {
        case .keepRunning:
            return false
        case .terminate:
            return true
        case .askUser:
            #if DEBUG
            if debugExecutionMode != .interactive {
                return true
            }
            #endif
            if NSClassFromString("XCTestCase") != nil && confirmLastWindowClosed == nil {
                return true
            }
            guard !lastWindowClosedPromptPending else { return false }
            lastWindowClosedPromptPending = true
            // Schedule on RunLoop.main (not DispatchQueue.main) so presenting the modal alert
            // and any subsequent termination happen outside `_dispatch_main_queue_drain`.
            scheduleOnMainRunLoop { [weak self] in
                self?.presentLastWindowClosedPrompt()
            }
            return false
        }
    }

    private func currentActiveScheduledTaskCount() -> Int {
        if let provider = activeScheduledTaskCountProvider {
            return max(0, provider())
        }
        return MainActor.assumeIsolated {
            feishuBridge?.activeScheduledTaskCount ?? 0
        }
    }

    private func presentLastWindowClosedPrompt() {
        defer { lastWindowClosedPromptPending = false }
        guard !terminationPending, !quitsWithoutAsking else { return }
        guard !windows.contains(where: { !$0.model.isClosed }) else { return }
        #if DEBUG
        if debugExecutionMode != .interactive { return }
        #endif
        let defaults = preferredDefaults()
        let keepRunning = WorkspacePreferencesStore.keepRunningAfterLastWindowClosed(in: defaults)
        let activeTasks = currentActiveScheduledTaskCount()
        switch Self.lastWindowClosedDecision(
            keepRunning: keepRunning,
            activeScheduledTaskCount: activeTasks
        ) {
        case .keepRunning:
            return
        case .terminate:
            scheduleTerminateAfterLastWindowClosed()
            return
        case .askUser:
            break
        }
        let outcome: LastWindowClosedPromptOutcome
        if let customPrompt = confirmLastWindowClosed {
            outcome = customPrompt(activeTasks)
        } else {
            outcome = MainActor.assumeIsolated {
                LastWindowClosedConfirmation.ask(activeTaskCount: activeTasks)
            }
        }
        if outcome.shouldTerminate {
            scheduleTerminateAfterLastWindowClosed()
        } else if outcome.rememberKeepRunning {
            WorkspacePreferencesStore.setKeepRunningAfterLastWindowClosed(true, in: defaults)
        }
    }

    private func scheduleTerminateAfterLastWindowClosed() {
        // Defer termination onto the main run loop so it never executes inside a serial
        // main-queue block (or mid-modal unwind) and `.terminateLater` can continue draining
        // `@MainActor` shutdown tasks and `DispatchQueue.main.asyncAfter` deadlines.
        scheduleOnMainRunLoop { [weak self] in
            guard let self, !self.terminationPending else { return }
            self.terminateAfterLastWindowClosed()
        }
    }
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu(title: "Fugue")
        menu.autoenablesItems = false
        var addedActivity = false
        for model in allLiveModels where !model.isClosed {
            for tab in model.tabs {
                for paneID in tab.paneIDs {
                    guard let pane = model.panes[paneID], !pane.isClosed, !model.paneIsMuted(paneID),
                          let status = pane.tabAttention, status.state != 0 else { continue }
                    if !addedActivity {
                        let header = NSMenuItem(title: "Active Programs", action: nil, keyEquivalent: "")
                        header.isEnabled = false
                        menu.addItem(header)
                        addedActivity = true
                    }
                    let title = "\(tab.label ?? pane.title) — \(status.message.isEmpty ? status.stateLabel : status.message)"
                    menu.addItem(ClosureMenuItem(title: title, symbol: "bolt.horizontal.circle") { [weak self, weak model] in
                        NSApp.activate(ignoringOtherApps: true)
                        guard let model else { return }
                        if model.window == nil, let host = self?.hostWindow(for: model) {
                            host.setActiveSession(model)
                        }
                        model.selectNotificationPane(paneID)
                    })
                }
            }
        }
        if addedActivity { menu.addItem(.separator()) }
        menu.addItem(ClosureMenuItem(title: "New Session", symbol: "rectangle.stack.badge.plus") { [weak self] in
            self?.newSession(nil)
        })
        menu.addItem(ClosureMenuItem(title: "New Window", symbol: "macwindow.badge.plus") { [weak self] in
            self?.newWindow(nil)
        })
        return menu
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminationPending {
            return (shutdownFinalizationPending || shutdowns.hasPending) ? .terminateLater : .terminateNow
        }
        guard quitConfirmed() else {
            relaunchCancelled()
            return .terminateCancel
        }
        if let defaults = sessionDefaults { SessionRestore.confirmRestore(defaults) }
        // Before anything closes: agent conversations are found from their running processes,
        // and active Feishu bindings are archived synchronously so relaunch restores prior topics.
        let resumedPaneIDs = saveSessionsForRestore()?.resumedAgentPaneIDs ?? []
        feishuBridge?.archiveActiveBindingsForShutdown()

        let asyncFinalizer: (@MainActor () async -> Void)?
        if let customFinalizer = feishuShutdownFinalizer {
            asyncFinalizer = customFinalizer
        } else if NSClassFromString("XCTestCase") == nil, let bridge = feishuBridge, bridge.hasActiveBoundTopics {
            asyncFinalizer = { await bridge.finalizeAllBoundTopicsForShutdown(resumedPaneIDs: resumedPaneIDs) }
        } else {
            asyncFinalizer = nil
        }

        if let asyncFinalizer {
            terminationPending = true
            shutdownFinalizationPending = true
            var barrierCompleted = false
            let finishBarrier: @MainActor () -> Void = { [weak self] in
                guard let self, !barrierCompleted else { return }
                barrierCompleted = true
                self.shutdownFinalizationPending = false
                self.closeOrDetachAllLiveModels()
                if self.shutdowns.hasPending {
                    self.shutdowns.whenFinished { [weak self] in
                        guard let self, self.terminationPending else { return }
                        self.replyToTermination(sender, true)
                    }
                } else if self.terminationPending {
                    self.replyToTermination(sender, true)
                }
            }
            // Topics the finalizer has not ended by the deadline stay for the next launch to resume.
            let leaveUnfinishedForResume: @MainActor () -> Void = { [weak self] in
                guard !barrierCompleted else { return }
                self?.feishuBridge?.dropBindingsLeftForResume(resumedPaneIDs)
            }
            let deadline = max(0, shutdownFinalizationDeadline)
            let finalizationTask = Task { @MainActor in
                await asyncFinalizer()
                finishBarrier()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + deadline) {
                finalizationTask.cancel()
                MainActor.assumeIsolated {
                    leaveUnfinishedForResume()
                    finishBarrier()
                }
            }
            return .terminateLater
        }

        closeOrDetachAllLiveModels()
        guard shutdowns.hasPending else { return .terminateNow }
        terminationPending = true
        shutdowns.whenFinished { [weak self] in
            guard let self, self.terminationPending else { return }
            self.replyToTermination(sender, true)
        }
        return .terminateLater
    }
    /// Quitting ends every program in every window, so it asks first while one is busy, by the rule that
    /// closing a session follows (`CloseConfirmation`). Closing the last window has asked already and its
    /// programs are gone by now. A relaunch that installs an update was chosen in the update notice, or
    /// waited for Fugue to be idle. Log out and restart come here too, as AppKit asks every app.
    private func quitConfirmed() -> Bool {
        if quitsWithoutAsking { return true }
        #if DEBUG
        // An alert would take the foreground from whatever drives a background or passive run.
        if debugExecutionMode != .interactive { return true }
        #endif
        if case .installing = MainActor.assumeIsolated({ FugueAppUpdater.shared.phase }) { return true }
        let busy = QuitConfirmation.busyPrograms(in: allLiveModels)
        return busy.isEmpty || confirmQuit(busy)
    }
    @MainActor func applicationWillTerminate(_ notification: Notification) {
        // Before anything else: Sparkle may replace the bundle the moment this process exits.
        FugueAppUpdater.shared.applicationWillTerminate()
        memoryPressureSource?.cancel(); memoryPressureSource = nil
        sessionAutosave.stop()
        FugueServerMonitor.shared.stopMonitoring()
        closeOrDetachAllLiveModels()
        FugueServerRuntime.shared?.disconnect()
        RemoteHostManager.shared.disconnectAllForShutdown()
        nativeNotifications?.stop();activityAudio.stop();stopLocalControl();feishuBridge?.stop();NSApp.dockTile.badgeLabel=nil
        #if DEBUG
        debugControl?.stop()
        if let debugSuite { UserDefaults.standard.removePersistentDomain(forName: debugSuite) }
        #endif
    }

    /// Settings › Terminal › Restore on Launch, saved at quit. With no window open there is nothing
    /// to add: the last window saved what it held as it closed. Returns what was saved.
    @discardableResult
    func saveSessionsForRestore() -> SessionRestoreSnapshot? {
        guard let defaults = sessionRestoreStore else { return nil }
        let snapshot = keepingAgentsOfPanesWhoseServerWentAway(sessionRestoreSnapshot(), defaults: defaults)
        guard !snapshot.windows.isEmpty else { return nil }
        sessionSaveGeneration += 1
        SessionRestore.save(snapshot, to: defaults)
        return snapshot
    }

    /// Panes of this Mac's fugue-server that it no longer runs: it stopped (the helper's Stop or
    /// Restart Server, a crash, `kill`), it said it is stopping (`server.stopping`), or the Terminal
    /// is stopping it. Their programs ended with it, so a save finds none of their agents, though
    /// the user ended none of them. Each id maps to the pane it was restored from, if any.
    ///
    /// Not the panes of a server whose terminals outlive it (PTY holders: a restart that keeps
    /// them, or a crash): their programs still run, so a save finds them as they are, and the
    /// next server takes them over (`FugueServerClient.terminalsOutliveConnection`).
    func panesWhoseServerWentAway() -> [UUID: UUID?] {
        var gone: [UUID: UUID?] = [:]
        for model in allLiveModels where !model.isClosed && !model.isRemoteSession {
            guard let client = model.serverClient,
                  localServerStopping || client.isServerStopping
                    || (!client.isConnected && !client.terminalsOutliveConnection) else { continue }
            for pane in model.panes.values { gone.updateValue(pane.restoredFromPaneID, forKey: pane.id) }
        }
        return gone
    }

    /// `snapshot` with each pane whose server went away, and where no agent was found now, keeping
    /// the agent the last saved snapshot gave it: that save was made while the agents ran (or kept
    /// them the same way), and an agent the user ended was saved as ended when it left its pane
    /// (`SessionAutosave`). An agent found running now is newer than any earlier save: a stopping
    /// server has not ended it yet.
    func keepingAgentsOfPanesWhoseServerWentAway(_ snapshot: SessionRestoreSnapshot, defaults: UserDefaults) -> SessionRestoreSnapshot {
        let gone = panesWhoseServerWentAway()
        guard !gone.isEmpty else { return snapshot }
        return snapshot.keepingAgents(of: Set(gone.keys), restoredFrom: gone.compactMapValues { $0 },
                                      from: SessionRestore.saved(in: defaults))
    }

    /// Closing the last window quits Fugue too, and its panes are gone by the time the app is asked
    /// to terminate. So what it holds is saved here, while its agents still run.
    private func saveSessionsBeforeClosing(_ closing: WorkspaceWindow) {
        func restorable(_ window: WorkspaceWindow) -> Bool { !window.model.isClosed }
        guard restorable(closing), !windows.contains(where: { $0 !== closing && restorable($0) }) else { return }
        MainActor.assumeIsolated { feishuBridge?.archiveActiveBindingsForShutdown() }
        guard let defaults = sessionRestoreStore else { return }
        if WorkspacePreferencesStore.keepRunningAfterLastWindowClosed(in: defaults) {
            SessionRestore.confirmRestore(defaults)
        }
        sessionSaveGeneration += 1
        SessionRestore.save(keepingAgentsOfPanesWhoseServerWentAway(sessionRestoreSnapshot(), defaults: defaults), to: defaults)
    }

    /// Where sessions are saved, or nil when the setting is off (unless armed for an update relaunch).
    private var sessionRestoreStore: UserDefaults? {
        guard let defaults = sessionDefaults else { return nil }
        return SessionRestore.shouldSaveOnShutdown(defaults) ? defaults : nil
    }

    /// Tests keep saved sessions out of the real preferences unless they supply their own.
    var sessionDefaults: UserDefaults? {
        NSClassFromString("XCTestCase") == nil || preferencesOverride != nil ? preferredDefaults() : nil
    }

    /// Saves what is open now while Fugue keeps running (`SessionAutosave`), so a crash, Force Quit or
    /// power loss reopens it. Only with the setting on; with no window open nothing newer exists, and a
    /// quit under way has made its own save.
    let sessionAutosave = SessionAutosave()
    /// Counts the saves started, so an autosave that finishes after a newer save keeps out of its way.
    private var sessionSaveGeneration = 0
    /// Finds each pane's agent conversation for an autosave. One at a time and off the main thread:
    /// it reads the agents' session files and asks the kernel about their processes, and on a
    /// busy machine those calls take seconds.
    private static let sessionAutosaveQueue = DispatchQueue(label: "fugue.session-autosave", qos: .utility)
    private var autosaveStore: UserDefaults? {
        guard !terminationPending, let defaults = sessionRestoreStore, SessionRestore.isEnabled(defaults) else { return nil }
        return defaults
    }
    /// The main thread only reads what the panes hold (`Pane.probe`); the agents are looked up on
    /// `sessionAutosaveQueue` and the snapshot is saved back here, unless the setting was turned
    /// off, a quit began or a newer save was made meanwhile.
    func autosaveSessions() {
        guard autosaveStore != nil else { return }
        var probes: [UUID: SessionRestoreSnapshot.Pane.Probe] = [:]
        let unresolved = sessionRestoreSnapshot { pane in
            let probe = SessionRestoreSnapshot.Pane.probe(pane)
            probes[probe.paneID] = probe
            return probe.unresolved
        }
        guard !unresolved.windows.isEmpty else { return }
        sessionSaveGeneration += 1
        let generation = sessionSaveGeneration
        Self.sessionAutosaveQueue.async { [weak self] in
            let observing = probes.mapValues(SessionRestoreSnapshot.Pane.resolveObserving)
            let resolved = observing.mapValues(\.pane)
            let snapshot = unresolved.mappingPanes { pane in pane.previousPaneID.flatMap { resolved[$0] } ?? pane }
            DispatchQueue.main.async {
                for (paneID, found) in observing {
                    if let pane = probes[paneID]?.pane, !pane.isClosed { found.observed?.record(on: pane) }
                }
                guard let self, generation == self.sessionSaveGeneration, let defaults = self.autosaveStore else { return }
                // Checked now, not when the panes were read: the server may have gone meanwhile.
                SessionRestore.save(self.keepingAgentsOfPanesWhoseServerWentAway(snapshot, defaults: defaults), to: defaults)
            }
        }
    }

    /// What is open now. `capture` makes each pane's record; the default looks up its agent in place.
    func sessionRestoreSnapshot(
        capture: (TerminalPane) -> SessionRestoreSnapshot.Pane = SessionRestoreSnapshot.Pane.capture
    ) -> SessionRestoreSnapshot {
        let order = NSApp?.orderedWindows ?? []
        let backToFront = windows.filter { !$0.model.isClosed }
            .sorted { (order.firstIndex(of: $0) ?? Int.max) > (order.firstIndex(of: $1) ?? Int.max) }
        var records: [SessionRestoreSnapshot.Window] = []
        // Mirror windows show the same sessions: the first of a group saved saves them, the
        // others name it and save only what they show (`mirrorOf`).
        var saved: [(store: WorkspaceSessionStore, index: Int, sessions: [UUID])] = []
        for window in backToFront {
            let store = window.model.sessionStore
            let sessions = store.sessions.contains { $0 === window.model } ? store.sessions : [window.model]
            if let source = saved.first(where: { entry in store.mirrorStores.contains { $0 === entry.store } }) {
                let models = source.sessions.map { id in sessions.first { $0.controlID == id } }
                let selected = models.map { model -> Int in
                    guard let model, let tab = model.selectedTab else { return 0 }
                    return model.tabs.firstIndex { $0.id == tab } ?? 0
                }
                let active = source.sessions.firstIndex(of: window.model.controlID) ?? 0
                records.append(.init(frame: .init(window.frame), sessions: [], activeSession: active,
                                     mirrorOf: source.index, mirrorSelectedTabs: selected))
                continue
            }
            var sessionRecords: [SessionRestoreSnapshot.Session] = []
            var ids: [UUID] = []
            var active = 0
            for session in sessions {
                guard !session.isRemoteSession, let record = session.sessionRestoreRecord(capture: capture) else { continue }
                if session === window.model { active = sessionRecords.count }
                sessionRecords.append(record)
                ids.append(session.controlID)
            }
            guard !sessionRecords.isEmpty else { continue }
            saved.append((store, records.count, ids))
            records.append(.init(frame: .init(window.frame), sessions: sessionRecords, activeSession: active))
        }
        return SessionRestoreSnapshot(windows: records)
    }

    /// Reopens what the last run saved; false when there is nothing to reopen. While a window is open the
    /// saved snapshot is this run's own autosave, and reopening it would duplicate what is on screen.
    func restoreSavedSessions() -> Bool {
        guard let defaults = sessionDefaults, !windows.contains(where: { !$0.model.isClosed }) else { return false }
        // Without a server a Release build opens no terminal: leave the snapshot for when it is back.
        guard FugueServerRuntime.allowsLocalPTY || FugueServerRuntime.shared?.isConnected == true,
              let snapshot = SessionRestore.takeForLaunch(from: defaults) else { return false }
        guard restoreSessions(snapshot) > 0 else { return false }
        // Reopened without failing, so it is kept again: a crash before the first autosave still has
        // it. `SessionRestore.take` counts restores that end without a quit and gives up after two.
        if SessionRestore.isEnabled(defaults) { SessionRestore.save(snapshot, to: defaults) }
        DispatchQueue.main.asyncAfter(deadline: .now() + SessionRestore.confirmationDelay) { [weak self] in
            if self != nil { SessionRestore.confirmRestore(defaults) }
        }
        return true
    }

    /// Opens one window per saved window; returns how many opened.
    @discardableResult
    func restoreSessions(_ snapshot: SessionRestoreSnapshot) -> Int {
        if let client = FugueServerRuntime.shared, client.isConnected {
            return restoreSessionsOnServer(snapshot, client: client)
        }
        guard FugueServerRuntime.allowsLocalPTY else { return 0 }
        var opened = 0
        for record in snapshot.windows {
            guard let first = record.sessions.first else { continue }
            let store = WorkspaceSessionStore()
            store.registry = sessionRegistry
            let window = WorkspaceWindow(directory: Self.existingDirectory(first.cwd), defaults: preferredDefaults(),
                                         startShell: false, sessionStore: store, sessionRegistry: sessionRegistry)
            register(window)
            var active: WorkspaceModel?
            for (index, session) in record.sessions.enumerated() {
                let model = index == 0 ? window.model
                    : window.model.createSession(cwd: Self.existingDirectory(session.cwd), startShell: false, select: false)
                if model.restore(session) == 0 {
                    if model === window.model { _ = model.newTab() } else { model.closeAll(); continue }
                }
                if index == record.activeSession { active = model }
            }
            if let active, active !== window.model { window.setActiveSession(active) }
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

    static func existingDirectory(_ path: String) -> String {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
            ? path : FugueStateDirectory.effectiveHomeDirectoryURL().path
    }

    func preferredDefaults() -> UserDefaults {
        #if DEBUG
        return preferencesOverride ?? debugDefaults ?? .app
        #else
        return preferencesOverride ?? .app
        #endif
    }

    /// A new window with one session in this Mac's fugue-server (started first when it is not
    /// running). Nil when a Release build cannot reach the server: it then offers to retry.
    @discardableResult
    func createWorkspaceWindow(directory: String, workspaceName: String? = nil, focus: Bool = true) -> WorkspaceWindow? {
        let priorWindow = (NSApp?.orderedWindows ?? []).compactMap { $0 as? WorkspaceWindow }.first(where: { !$0.model.isClosed })
            ?? windows.last(where: { !$0.model.isClosed })
        let windowStore = WorkspaceSessionStore()
        windowStore.registry = sessionRegistry
        let window: WorkspaceWindow
        let client = FugueServerRuntime.connectedClient()
        if let client, let dto = try? client.createSession(label: workspaceName, cwd: directory) {
            window = WorkspaceWindow(model: makeServerModel(dto, client: client, store: windowStore, cwd: directory))
        } else if !FugueServerRuntime.allowsLocalPTY {
            FugueServerRuntime.onUnavailable?()
            return nil
        } else {
            window = WorkspaceWindow(directory: directory, defaults: preferredDefaults(), sessionStore: windowStore, sessionRegistry: sessionRegistry)
            if let workspaceName, !workspaceName.isEmpty {
                _ = try? window.model.setWorkspaceName(workspaceName)
            }
        }
        if let priorWindow {
            let cascaded = priorWindow.cascadeTopLeft(from: NSPoint(x: priorWindow.frame.minX, y: priorWindow.frame.maxY))
            window.setFrameTopLeftPoint(cascaded)
        }
        register(window)
        #if DEBUG
        if debugBackground {
            window.contentView?.layoutSubtreeIfNeeded()
            return window
        }
        if debugExecutionMode == .passive {
            window.orderBack(nil)
            return window
        }
        #endif
        if focus {
            window.makeKeyAndOrderFront(nil)
        } else {
            window.orderBack(nil)
        }
        return window
    }

    /// URL schemes this build answers: `fugue`, plus every scheme its Info.plist declares. Production declares
    /// only `fugue`; `scripts/build.sh --dev` declares `fugue-dev` instead, so links meant for the dev build reach
    /// it while `fugue://` stays with the installed app.
    static func handledURLSchemes(infoDictionary: [String: Any]?) -> Set<String> {
        var schemes: Set<String> = ["fugue"]
        for type in (infoDictionary?["CFBundleURLTypes"] as? [[String: Any]]) ?? [] {
            for scheme in (type["CFBundleURLSchemes"] as? [String]) ?? [] { schemes.insert(scheme.lowercased()) }
        }
        return schemes
    }

    enum DeepLinkDestination: Equatable {
        case settings(SettingsPage?)
        case diagnostics
        case activateOnly
    }

    static func deepLinkDestination(for url: URL, infoDictionary: [String: Any]?) -> DeepLinkDestination? {
        guard !url.isFileURL,
              let scheme = url.scheme?.lowercased(),
              handledURLSchemes(infoDictionary: infoDictionary).contains(scheme) else {
            return nil
        }
        switch url.host?.lowercased() {
        case "settings":
            let page = SettingsPage(rawValue: url.pathComponents.dropFirst().first?.lowercased() ?? "")
            return .settings(page)
        case "diagnostics":
            return .diagnostics
        default:
            return .activateOnly
        }
    }

    /// Folders (and a file's folder) open in a new tab of the frontmost window;
    /// `fugue://settings[/page]` and `fugue://diagnostics` (or the build's own scheme, such as
    /// `fugue-dev://`) open those windows.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard !terminationPending else { return }
        // A URL or Finder open arrives before Fugue is frontmost; use its front window.
        var frontModel: WorkspaceModel? { active ?? NSApp.orderedWindows.lazy.compactMap { ($0 as? WorkspaceWindow)?.model }.first { !$0.isClosed } }
        for url in urls {
            if url.isFileURL {
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
                let directory = isDirectory.boolValue ? url.path : url.deletingLastPathComponent().path
                if let model = frontModel {
                    _ = model.newTab(cwd: directory); model.window?.makeKeyAndOrderFront(nil)
                } else { createWorkspaceWindow(directory: directory) }
                NSApp.activate(ignoringOtherApps: true)
            } else if let destination = Self.deepLinkDestination(for: url, infoDictionary: Bundle.main.infoDictionary) {
                switch destination {
                case .settings(let page):
                    if frontModel == nil { newWindow(nil) }
                    guard let model = frontModel else { continue }
                    presentSettings(for: model, page: page, activate: true)
                case .diagnostics: diagnostics(nil); NSApp.activate(ignoringOtherApps: true)
                case .activateOnly: NSApp.activate(ignoringOtherApps: true)
                }
            }
        }
    }
    func defaultWindowDirectory() -> String {
        let arguments = CommandLine.arguments
        if let flag = arguments.firstIndex(of: "--cwd"), arguments.indices.contains(flag + 1) { return arguments[flag + 1] }
        let cwd = FileManager.default.currentDirectoryPath
        return cwd == "/" ? FugueStateDirectory.effectiveHomeDirectoryURL().path : cwd
    }
    @objc func newWindow(_ sender: Any?) {
        guard !terminationPending else { return }
        let arguments = CommandLine.arguments
        let directory = defaultWindowDirectory()
        guard let window = createWorkspaceWindow(directory: directory) else { return }
        if arguments.contains("--demo") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak window] in
                guard let window else { return }
                let model = window.model
                guard let first = model.focusedPane else { return }
                model.split(.columns)
                guard let right = model.focusedPane else { return }
                model.focus(first.id); model.split(.rows)
                guard let lower = model.focusedPane else { return }
                let demo = Bundle.main.url(forResource: "showcase", withExtension: "sh")?.path ?? directory + "/examples/showcase.sh"
                for (pane, mode) in [(first, "workspace"), (right, "colors"), (lower, "layout")] {
                    let quote = POSIXShell.quote(demo)
                    pane.send(Data("sh \(quote) \(mode)\n".utf8))
                }
                if !model.tabs.isEmpty { model.tabs[0].label = "Local development" }
                model.focus(first.id)
            }
        }
    }
    func configureModel(_ model: WorkspaceModel) {
        model.sessionRegistry = sessionRegistry
        model.sessionStore.registry = sessionRegistry
        model.agentIntegrations = agentIntegrations
        model.feishuBridge = feishuBridge
        model.localControlEndpoint = localControl?.path
        sessionAutosave.observe(model)
        connectShortcuts(model: model)
        connectNotifications(model: model)
        model.onPresentTab = { [weak self, weak model] tab, placement in
            guard let self, let sourceModel = model,
                  let window = sourceModel.window as? WorkspaceWindow,
                  self.windows.contains(where: { $0 === window }),
                  window.attachedSheet == nil, NSApp.modalWindow == nil,
                  let moving = sourceModel.tabs.first(where: { $0.id == tab }) else { return nil }
            // A window of its own means a session list of its own: windows never share sessions.
            let folder = sourceModel.panes[moving.focused]?.currentDirectory() ?? sourceModel.initialDirectory
            let destinationStore = WorkspaceSessionStore()
            destinationStore.registry = self.sessionRegistry
            let destination = WorkspaceWindow(directory: folder, defaults: self.preferredDefaults(), startShell: false,
                                              sessionStore: destinationStore, sessionRegistry: self.sessionRegistry)
            _ = try? destination.model.setWorkspaceName(sourceModel.workspaceName)
            let animated = sourceModel.animationStyle.allowsMotion(reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
            destination.animationBehavior = animated ? .documentWindow : .none
            self.register(destination)
            guard sourceModel.moveTab(tab, to: destination.model) else { destination.close(); return nil }
            if let placement { destination.placeTabPresentation(placement) }
            #if DEBUG
            if self.debugBackground { destination.contentView?.layoutSubtreeIfNeeded(); return destination }
            if self.debugExecutionMode == .passive { destination.orderBack(nil); return destination }
            #endif
            destination.revealTabPresentation(animated: animated)
            return destination
        }
        model.onMirrorTab = { [weak self, weak model] tab, placement in
            guard let self, let window = model?.window as? WorkspaceWindow else { return nil }
            return self.openMirrorWindow(of: window, showing: tab, placement: placement)
        }
        model.sessionFactory = { [weak self] cwd, store, startShell in
            guard let self else {
                return WorkspaceModel(cwd: cwd, startShell: startShell, sessionStore: store)
            }
            if startShell, let client = FugueServerRuntime.connectedClient(),
               let dto = try? client.createSession(cwd: cwd) {
                let next = self.makeServerModel(dto, client: client, store: store, cwd: cwd)
                self.configureModel(next)
                return next
            }
            // Release: no server, so the session below opens no terminal (`createPane` refuses
            // and says why) and the app offers to start the server again.
            store.registry = self.sessionRegistry
            let next = WorkspaceModel(cwd: cwd, defaults: self.preferredDefaults(), startShell: startShell, sessionStore: store, sessionRegistry: self.sessionRegistry)
            self.configureModel(next)
            return next
        }
    }
    func register(_ window: WorkspaceWindow) {
        configureModel(window.model)
        window.onClose = { [weak self] closed in self?.windows.removeAll { $0 === closed };self?.refreshActivityBadge() }
        window.onWillClose = { [weak self] closing in self?.saveSessionsBeforeClosing(closing) }
        windows.append(window)
    }
    @MainActor @objc func newSession(_ sender: Any?) {
        guard !terminationPending else { return }
        if let model = active {
            model.createSessionOnCurrentHost()
        } else {
            newWindow(sender)
        }
    }
    @objc func changeSession(_ sender: Any?) { active?.toggleSessionPopup() }
    @objc func goToAnything(_ sender: Any?) { active?.toggleSessionPopup() }
    @objc func nextSession(_ sender: Any?) { active?.nextSession(1) }
    @objc func previousSession(_ sender: Any?) { active?.nextSession(-1) }
    @objc func closeSession(_ sender: Any?) {
        guard let model = active else { return }
        model.requestCloseSession(model.controlID)
    }
    @objc func collapseSession(_ sender: Any?) {
        guard let model = active else { return }
        model.toggleSessionCollapsed(model.controlID)
    }
    @objc func collapseOtherSessions(_ sender: Any?) {
        guard let model = active else { return }
        model.collapseOtherSessions(keeping: model.controlID)
    }
    @objc func moveTabToWindow(_ sender: Any?) { active?.presentTab() }
    @objc func newTab(_ sender: Any?) { active?.newTab() }
    @objc func splitColumns(_ sender: Any?) { active?.split(.columns) }
    @objc func splitRows(_ sender: Any?) { active?.split(.rows) }
    @objc func splitLeft(_ sender: Any?) { active?.split(.left) }
    @objc func splitUp(_ sender: Any?) { active?.split(.up) }
    @objc func splitBestFit(_ sender: Any?) { active?.splitBestFit() }
    @objc func balanceSplits(_ sender: Any?) { active?.balanceSplits() }
    @objc func focusPaneDirection(_ sender: NSMenuItem) {
        guard PaneDirection.allCases.indices.contains(sender.tag) else { return }
        active?.focusPane(PaneDirection.allCases[sender.tag])
    }
    @objc func movePaneDirection(_ sender: NSMenuItem) {
        guard PaneDirection.allCases.indices.contains(sender.tag) else { return }
        active?.movePane(PaneDirection.allCases[sender.tag])
    }
    @objc func zoomPane(_ sender: Any?) { active?.zoom() }
    @objc func floatPane(_ sender: Any?) { active?.toggleFloating() }
    @objc func closePane(_ sender: Any?) { active?.requestClosePane() }
    @objc func closeTab(_ sender: Any?) {
        guard let model = active, let id = model.selectedTab else { return }
        model.requestCloseTab(id)
    }
    @objc func closeWindow(_ sender: Any?) { active?.window?.performClose(sender) }
    @objc func toggleFullScreen(_ sender: Any?) { active?.window?.toggleFullScreen(sender) }
    @objc func dismissNotice(_ sender: Any?) {
        if active?.applicationLinks.notice != nil {
            active?.applicationLinks.dismiss()
        } else if let pane = active?.agentCommandNoticePane {
            pane.agentCommandNoticeDismissed = true
        } else {
            MainActor.assumeIsolated {
                // The notice on screen, as `WorkspaceNoticeHost` picks it.
                if FugueAppUpdater.shared.visibleNoticePhase == nil, InstallCatchUpController.shared.dismissNotice() { return }
                FugueAppUpdater.shared.dismissNotice()
            }
        }
        active?.restoreTerminalFocus()
    }
    @objc func checkForUpdates(_ sender: Any?) {
        Task { @MainActor in
            FugueAppUpdater.shared.checkForUpdates()
        }
    }
    @objc func installUpdate(_ sender: Any?) {
        Task { @MainActor in
            _ = FugueAppUpdater.shared.installUpdateNow()
        }
    }
    @objc func relaunchUpdateWhenIdle(_ sender: Any?) {
        Task { @MainActor in
            _ = FugueAppUpdater.shared.scheduleRelaunchWhenIdle()
        }
    }

    /// What "Install when Idle" weighs before relaunching: the windows, working agents, and programs
    /// the relaunch would end for good.
    ///
    /// Only the panes `subject` ends count for the last two. Relaunching the app (an app update)
    /// ends what runs in this process, a Debug build's local PTYs: terminals in `fugue-server`, on
    /// this Mac or a remote host, keep running without the app, so their agents and programs no
    /// longer hold an app update back. They hold back the restart of this Mac's server instead
    /// (`.serverRestart`, `serverRestartIdleDecision`), which is what ends them.
    func updateIdleContext(for subject: UpdateIdleSubject = .appRelaunch, automation: AppUpdateAutomation,
                           userRequestedIdleInstall: Bool, hasReadyUpdate: Bool) -> AppUpdateIdleContext {
        let liveWindows = windows.filter { !$0.model.isClosed }
        let visible = !NSApp.isHidden && liveWindows.contains { $0.isVisible && !$0.isMiniaturized }
        let fullScreen = liveWindows.contains { $0.styleMask.contains(.fullScreen) }
        let modal = NSApp.modalWindow != nil || liveWindows.contains { $0.attachedSheet != nil }
        func ends(_ pane: TerminalPane, of model: WorkspaceModel) -> Bool {
            guard !pane.isClosed else { return false }
            switch subject {
            case .appRelaunch: return !pane.isServerBacked
            case .serverRestart: return pane.isServerBacked && !model.isRemoteSession
            }
        }
        let agentWorking = allLiveModels.contains { model in
            !model.isClosed && model.panes.values.contains { ends($0, of: model) && $0.tabAttention?.state == 1 }
        }
        var context = AppUpdateIdleContext(
            automation: automation,
            userRequestedIdleInstall: userRequestedIdleInstall,
            hasReadyUpdate: hasReadyUpdate,
            anyWindowVisible: visible,
            anyWindowFullScreen: fullScreen,
            anyModalOrSheetPresented: modal,
            anyAgentWorking: agentWorking
        )
        // Telling an agent the relaunch resumes from any other program reads the pane's processes, and
        // this runs every few seconds while an update waits. So it is asked last, only when nothing
        // above already defers the install.
        if AppUpdateIdlePolicy.evaluate(context) == .installNow {
            context.anyForegroundProgramRunning = allLiveModels.contains { model in
                !model.isClosed && model.panes.values.contains { ends($0, of: model) && $0.relaunchWouldEndItsProgram }
            }
        }
        return context
    }

    func refreshInstallCatchUpMenu() { menuController.refreshInstallCatchUpItems() }

    @MainActor private func configureAppUpdater() {
        let updater = FugueAppUpdater.shared
        updater.configure(defaults: preferredDefaults())
        updater.onBeforeInstallRelaunch = { [weak self] in
            guard let self else { return }
            SessionRestore.markOneShotUpdateRestore(self.preferredDefaults())
            // The launch that follows finishes the server's update when nothing would be lost
            // (`finishServerUpdateAtLaunch`).
            AppRelaunchStamp(at: Date(), reason: .appUpdate, activate: true, reopensWindows: false)
                .write(to: self.preferredDefaults())
        }
        updater.idleStateProvider = { [weak self] in
            guard let self else {
                return AppUpdateIdleContext(
                    automation: .notify, userRequestedIdleInstall: false, hasReadyUpdate: false,
                    anyWindowVisible: true, anyWindowFullScreen: false, anyModalOrSheetPresented: false,
                    anyAgentWorking: false
                )
            }
            return self.updateIdleContext(
                automation: updater.automation,
                userRequestedIdleInstall: updater.phase.isScheduledOnIdle,
                hasReadyUpdate: updater.phase.isReadyToInstall
            )
        }
        updater.onStatusChanged = { [weak self] in
            self?.menuController.refreshUpdateMenuItemTitle()
        }
        updater.startDeferred()
    }
    @objc func nextPane(_ sender: Any?) { active?.nextPane() }
    @objc func previousPane(_ sender: Any?) { active?.nextPane(-1) }
    @objc func nextTab(_ sender: Any?) { active?.nextTab() }
    @objc func previousTab(_ sender: Any?) { active?.nextTab(-1) }
    @objc func moveTabLeft(_ sender: Any?) { active?.moveTab(-1) }
    @objc func moveTabRight(_ sender: Any?) { active?.moveTab(1) }
    @objc func palette(_ sender: Any?) { active?.showPalette.toggle() }
    @objc func activity(_ sender: Any?) { active?.toggleActivity() }
    func presentSettings(for model: WorkspaceModel, page: SettingsPage? = nil, target: String? = nil, activate: Bool = false) {
        ShortcutToolTipController.shared.dismiss()
        if let existing = NSApp.windows.compactMap({ $0 as? WorkspaceSettingsWindow }).first(where: {
            $0.isVisible && $0.workspaceModel === model
        }) {
            if let page {
                existing.settingsNavigation?.select(page, target: target)
            }
            model.settingsPresentationPending = false
            model.pendingSettingsActivate = false
            if activate { NSApp.activate(ignoringOtherApps: true) }
            existing.makeKeyAndOrderFront(nil)
            return
        }
        if let page {
            model.pendingSettingsPage = page
            model.pendingSettingsTarget = target
        }
        model.pendingSettingsActivate = activate
        model.showSettings = true
        if activate { NSApp.activate(ignoringOtherApps: true) }
    }

    @objc func openWebShellSettings(_ sender: Any?) {
        let front = active ?? NSApp.orderedWindows.lazy.compactMap { ($0 as? WorkspaceWindow)?.model }.first { !$0.isClosed }
        guard let model = front else { return }
        presentSettings(for: model, page: .integrations, target: "web-shell", activate: true)
    }

    @objc func settings(_ sender: Any?) {
        if let window = windowContext().key as? WorkspaceSettingsWindow { window.makeKeyAndOrderFront(nil) }
        else if let model = active {
            presentSettings(for: model)
        }
    }
    private var aboutController: FugueAboutWindowController?
    private var appIconController: AppIconController?
    private var visibilityHotKey: GlobalVisibilityHotKey?
    @objc func aboutFugue(_ sender: Any?) {
        let info = DeveloperInstallation(endpoint: localControl?.path)
        if aboutController == nil {
            aboutController = FugueAboutWindowController()
        }
        aboutController?.present(version: info.version, build: info.build)
    }
    @objc func renameWorkspace(_ sender: Any?) { active?.renameWorkspace() }
    @objc func renameTab(_ sender: Any?) { active?.renameTab() }
    @objc func changeTheme(_ sender: Any?) {
        if let settingsWindow = windowContext().key as? WorkspaceSettingsWindow {
            settingsWindow.settingsNavigation?.select(.themes)
            settingsWindow.makeKeyAndOrderFront(nil)
            return
        }
        guard let model = active else { return }
        presentSettings(for: model, page: .themes)
    }
    @objc func chooseInterfaceStyle(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? String,
              let style = WorkspaceInterfaceAppearance.Style(rawValue: value),
              let model = active else { return }
        model.interfaceAppearance.style = style
    }
    @objc func toggleTintWithTheme(_ sender: Any?) {
        guard let model = active else { return }
        model.interfaceAppearance.tintWithTheme.toggle()
    }
    @objc func toggleTabButton(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let button = WorkspaceTabBarButton(rawValue: raw),
              let model = active else { return }
        model.toggleTabButton(button)
    }
    @objc func toggleShowPaneHeaders(_ sender: Any?) {
        guard let model = active else { return }
        model.showsPaneHeaders.toggle()
    }
    @objc func togglePaneButton(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let button = WorkspacePaneHeaderButton(rawValue: raw),
              let model = active, model.showsPaneHeaders else { return }
        model.togglePaneButton(button)
    }
    @objc func copyVersionInfo(_ sender: Any?) {
        let info = DeveloperInstallation(endpoint: localControl?.path)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("Fugue \(info.version) (\(info.build))", forType: .string)
    }
    @objc func copyDebugInfo(_ sender: Any?) {
        let info = DeveloperInstallation(endpoint: localControl?.path)
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        let workspaceSummary = allLiveModels.filter { !$0.isClosed }.map { session in
            "\(session.workspaceName) (tabs=\(session.tabs.count), panes=\(session.panes.count))"
        }.joined(separator: ", ")
        let payload = "\(info.details)\nmacOS: \(osVersion)\nSessions: \(workspaceSummary.isEmpty ? "none" : workspaceSummary)"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(payload, forType: .string)
    }
    @objc func importThemeFile(_ sender: Any?) {
        let model = (windowContext().key as? WorkspaceSettingsWindow)?.workspaceModel ?? active
        guard let model, !model.isClosed, !model.themeImportLoading else { return }
        settings(sender); model.importThemeFile = true
    }
    @objc func chooseColorScheme(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? String,
              let scheme = WorkspaceColorScheme(rawValue: value), let model = active else { return }
        model.colorScheme = scheme
    }
    @objc func choosePaneStyle(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? String,
              let style = WorkspacePaneStyle(rawValue: value), let model = active else { return }
        model.paneStyle = style
    }
    @objc func chooseTabStyle(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? String, let style = WorkspaceTabStyle(rawValue: value), let model = active else { return }
        model.tabStyle = style
    }
    @objc func toggleSidebar(_ sender: Any?) { active?.toggleSidebar() }
    @objc func toggleTabStyle(_ sender: Any?) { active?.toggleTabStyle() }
    @objc func openFolder(_ sender: Any?) { active?.chooseDirectory() }
    @objc func insertPath(_ sender: Any?) { active?.insertPath() }
    @objc func goToDirectory(_ sender: Any?) { active?.goToDirectory() }
    @objc func largerFont(_ sender: Any?) { active?.changeFont(1) }
    @objc func smallerFont(_ sender: Any?) { active?.changeFont(-1) }
    @objc func resetFont(_ sender: Any?) { active?.fontSize = 12 }
    @objc func chooseTab(_ sender: NSMenuItem) { active?.selectTab(index: sender.tag) }
    @objc func find(_ sender: Any?) { active?.find() }
    @objc func findOlder(_ sender: Any?) { active?.findNext(older: true) }
    @objc func findNewer(_ sender: Any?) { active?.findNext(older: false) }
    @objc func scrollTop(_ sender: Any?) { active?.scrollHistory(toTop: true) }
    @objc func scrollBottom(_ sender: Any?) { active?.scrollHistory(toTop: false) }

    @objc func resizePaneFromShortcut(_ sender:NSMenuItem) {
        guard let value=sender.representedObject as?[String:Any],let raw=value["direction"]as?String,let direction=PaneDirection(rawValue:raw),let amount=value["amount"]as?Double else{return}
        active?.resizeFocusedPane(direction,amount:amount)
    }
    /// A plain Quit item: AppKit only attaches its "Quit and Keep Windows" alternate to `terminate:` items.
    @objc func quitFugue(_ sender: Any?) { NSApp.terminate(sender) }

    @objc func expandSession(_ sender: Any?) {
        guard let model = active, model.isSessionCollapsed(model.controlID) else { return }
        model.toggleSessionCollapsed(model.controlID)
    }
    @objc func closePaneOnly(_ sender: Any?) { active?.closePane() }
    @objc func movePaneToNewTab(_ sender: Any?) { active?.movePaneToNewTab() }
    @objc func movePaneToTab(_ sender: Any?) { active?.choosePaneTabDestination() }
    /// Shows Fugue from any app, or hides it when it is in front (also bound globally).
    @objc func toggleVisibility(_ sender: Any?) {
        if NSApp.isActive, NSApp.windows.contains(where: { $0.isVisible && $0.isKeyWindow }) { NSApp.hide(nil); return }
        NSApp.unhide(nil); NSApp.activate(ignoringOtherApps: true)
        if !NSApp.windows.contains(where: { $0 is WorkspaceWindow && $0.isVisible }) {
            if !restoreAfterServerRestartIfDue(), !restoreSavedSessions() { newWindow(nil) }
        }
        else {
            let frontmost = NSApp.orderedWindows.first {
                $0.isVisible && !$0.isMiniaturized && ($0 is WorkspaceSettingsWindow || $0 is WorkspaceWindow)
            }
            frontmost?.makeKeyAndOrderFront(nil)
        }
    }
    @objc func openOnboarding(_ sender: Any?) { OnboardingSession.open(delegate: self) }
    @objc func grantPermissions(_ sender: Any?) { SystemPermissionsWindow.show() }
    @objc func changeShortcut(_ sender: Any?) {
        let front = active ?? NSApp.orderedWindows.lazy.compactMap { ($0 as? WorkspaceWindow)?.model }.first { !$0.isClosed }
        guard let model = front else { return }
        // Build 1853 opens the Change Shortcut palette page.
        model.window?.makeKeyAndOrderFront(nil)
        model.openPaletteSubpage(.changeShortcut)
    }
    @objc func installAgents(_ sender: Any?) {
        agentIntegrations?.setEnabled(true)
        let front = active ?? NSApp.orderedWindows.lazy.compactMap { ($0 as? WorkspaceWindow)?.model }.first { !$0.isClosed }
        guard let model = front else { return }
        presentSettings(for: model, page: .integrations)
    }
    @MainActor @objc func refreshSessions(_ sender: Any?) {
        allLiveModels.forEach { $0.objectWillChange.send() }
        for host in RemoteHostManager.shared.connectedHosts {
            RemoteHostManager.shared.reconnect(hostID: host.id)
        }
    }
    @objc func minimizeFloating(_ sender: Any?) { active?.toggleMinimizeFloating() }
    @objc func minimizeAllFloating(_ sender: Any?) { active?.toggleMinimizeAllFloating() }
    @objc func jumpToPreviousPrompt(_ sender: Any?) { active?.jumpToPrompt(-1) }
    @objc func jumpToNextPrompt(_ sender: Any?) { active?.jumpToPrompt(1) }
    @objc func copyPaneID(_ sender: Any?) {
        guard let pane = active?.focusedPane else { return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString("block:" + pane.id.uuidString, forType: .string)
    }
    /// This app's client ID for Lua `ctx.client_id`; Fugue has one client per launch.
    static let clientID = "client:" + UUID().uuidString.lowercased()
    @objc func clearTerminal(_ sender: Any?) { active?.focusedPane?.view?.clearTerminal() }
    // Build 1758 key-binding actions without menu or palette entries.
    @objc func scrollFocusedPageUp(_ sender: Any?) { active?.focusedPane?.view?.scrollPageUp(nil) }
    @objc func scrollFocusedPageDown(_ sender: Any?) { active?.focusedPane?.view?.scrollPageDown(nil) }
    @objc func closeOtherTabs(_ sender: Any?) { active?.requestCloseOtherTabs() }
    @objc func closeOtherPanes(_ sender: Any?) { active?.requestCloseOtherPanes() }
    @objc func newFloatingPane(_ sender: Any?) { active?.newFloatingPane() }
    @objc func renamePane(_ sender: Any?) { active?.renamePane() }
    @objc func relayToAgent(_ sender: Any?) { active?.openAgentRelayPalette() }
    @objc func copyFromPane(_ sender: Any?) { active?.focusedPane?.view?.copy(nil) }
    @objc func pasteIntoPane(_ sender: Any?) { active?.focusedPane?.view?.paste(nil) }
    @objc func selectAllInPane(_ sender: Any?) { active?.focusedPane?.view?.selectAll(nil) }
    @objc func resetTerminal(_ sender: Any?) { active?.focusedPane?.view?.resetTerminal() }
    @objc func showActivityBySession(_ sender: Any?) { active?.showSidebarActivity(grouping: .session) }
    @objc func showActivityByPriority(_ sender: Any?) { active?.showSidebarActivity(grouping: .priority) }
    @objc func focusTabFilter(_ sender: Any?) { active?.focusSidebarFilter() }
    @objc func toggleWorkspaceFullScreen(_ sender: Any?) { active?.window?.toggleFullScreen(sender) }
    @objc func diagnostics(_ sender: Any?) { FugueDiagnosticsWindow.show(model: active) }
    @objc func showFugueHelp(_ sender: Any?) {
        guard let url = FugueResources.bundle?.url(forResource: "index", withExtension: "html", subdirectory: "Help") else { return }
        NSWorkspace.shared.open(url)
    }
    @objc func reloadConfiguration(_ sender:Any?){shortcutController?.reloadConfiguration()}
    @objc func copyConfigurationPath(_ sender:Any?){shortcutController?.copyConfigurationPath()}

    static func localize(_ menu: NSMenu) {
        AppMenuController.localize(menu)
    }

    func buildMenu() {
        menuController.buildMenu()
    }
}

