import AppKit
import Combine
import Foundation
import FugueFoundation
import FugueUpdateKit
import Network
import Sparkle

/// Owns Fugue's Sparkle 2 auto-update lifecycle with:
/// - Lazy deferred startup (~4 s post-launch, skipped in DEBUG / XCTest) to keep cold-start CPU and memory flat.
/// - Non-modal capsule notice state machine aligned with Build 2061 (`Notify` / `Download` / `Install when Idle`).
/// - `NWPathMonitor` awareness to pause background downloads on personal hotspots and Low Data Mode.
/// - Idle-install observer that waits until windows are hidden/unfocused, no coding agent is actively working,
///   and no terminal runs a program the relaunch would end for good (agents that session restore resumes may stay open).
/// - One-shot `SessionRestore` guarantee before relaunch so terminal tabs and agent conversations are never lost.
@MainActor
final class FugueAppUpdater: NSObject, ObservableObject {
    static let shared = FugueAppUpdater()

    nonisolated static let automationDefaultsKey = AppUpdateSettings.automationDefaultsKey
    nonisolated static let channelDefaultsKey = AppUpdateSettings.channelDefaultsKey
    nonisolated static let feedURLDefaultsKey = AppUpdateSettings.feedURLDefaultsKey
    static let checkIntervalSeconds: TimeInterval = AppUpdateSettings.checkIntervalSeconds

    /// The snapshot of the running bundle for this install was started
    /// (`prepareRunningBundleSnapshot`); `runningBundleSnapshot` is left when it ended.
    private(set) var keptRunningBundle = false
    private let runningBundleSnapshot = DispatchGroup()
    private let runningBundleSnapshotCancel = CancelFlag()
    /// `RetiredBundles.snapshot(_:isCancelled:)`, run off the main thread; tests replace it.
    var snapshotRunningBundle: @Sendable (URL, @escaping @Sendable () -> Bool) -> URL? = { RetiredBundles.snapshot($0, isCancelled: $1) }
    /// The bundle a staged update replaces; nil outside an app (tests set it).
    var runningBundle: URL? = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main.bundleURL : nil
    /// How long quitting, or Sparkle's last step, waits for the snapshot: a slow file system (an
    /// endpoint security scanner can hold `link(2)` for a minute) must not hold the app.
    static let runningBundleSnapshotWait: TimeInterval = 1.5

    /// A thread-safe stop flag for the background snapshot.
    final class CancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var set = false
        func cancel() { lock.lock(); set = true; lock.unlock() }
        var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return set }
    }

    @Published private(set) var phase: AppUpdatePhase = .idle {
        didSet {
            if phase != oldValue {
                onStatusChanged?()
            }
        }
    }
    @Published private(set) var noticeDismissed = false
    @Published var automation: AppUpdateAutomation = .download {
        didSet {
            guard automation != oldValue else { return }
            defaults.set(automation.rawValue, forKey: Self.automationDefaultsKey)
            if case .readyToInstall(let v, let b, _) = phase {
                let scheduleIdle = automation == .install || userRequestedIdleInstall
                phase = .readyToInstall(version: v, build: b, scheduledOnIdle: scheduleIdle)
                updateIdleObserverArming()
            }
            onStatusChanged?()
        }
    }
    @Published var channel: AppUpdateChannel = .stable {
        didSet {
            guard channel != oldValue else { return }
            defaults.set(channel.rawValue, forKey: Self.channelDefaultsKey)
            onStatusChanged?()
        }
    }
    @Published private(set) var lastCheckDate: Date?
    @Published private(set) var isExpensiveNetwork = false
    @Published private(set) var isConstrainedNetwork = false

    /// Called right before Sparkle terminates Fugue to install an update (arms one-shot SessionRestore).
    var onBeforeInstallRelaunch: (() -> Void)?
    /// Provides live workspace idle context for `Install when Idle` / `Relaunch when Idle`.
    var idleStateProvider: (() -> AppUpdateIdleContext)?
    /// Fired whenever update phase or automation changes so App menu / status menu titles stay in sync.
    var onStatusChanged: (() -> Void)?

    private let driver = FugueUpdateDriver()
    private var defaults: UserDefaults
    private var feedURLOverride: String?
    private var publicKeyOverride: String?

    private var sparkleUpdater: SPUUpdater?
    private var schedulerStarted = false
    private var deferredStartupWork: DispatchWorkItem?
    private var revertToIdleWork: DispatchWorkItem?

    private var pathMonitor: NWPathMonitor?
    private var idleTimer: Timer?
    private var idleNotifications: [NSObjectProtocol] = []

    // Active Sparkle session callbacks & metadata.
    private var activeUserInitiated = false
    private var userRequestedIdleInstall = false
    private var pendingVersion = ""
    private var pendingBuild = ""
    private var pendingReleaseSummary: String?
    private var downloadReceivedBytes: UInt64 = 0
    private var downloadExpectedBytes: UInt64 = 0
    private var lastProgressEmitTime: CFTimeInterval = 0

    private var cancelCheckHandler: (() -> Void)?
    private var updateFoundReply: ((SPUUserUpdateChoice) -> Void)?
    private var downloadCancelHandler: (() -> Void)?
    private var readyToInstallReply: ((SPUUserUpdateChoice) -> Void)?
    private var errorAcknowledgeHandler: (() -> Void)?

    /// Non-nil when the capsule notice should currently be rendered in workspace windows.
    var visibleNoticePhase: AppUpdatePhase? {
        guard !noticeDismissed, phase.showsNotice else { return nil }
        return phase
    }

    var currentShortVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? FugueVersion.shortVersion
    }

    var currentBuildNumber: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "0"
    }

    /// Effective update channel, reflecting live `defaults write local.fugue.terminal updateChannel beta` overrides.
    var effectiveChannel: AppUpdateChannel {
        AppUpdateSettings.channel(fromDefaultsValue: defaults.string(forKey: Self.channelDefaultsKey)) ?? channel
    }

    var resolvedFeedURLString: String? {
        AppUpdateSettings.resolvedFeedURLString(
            customFeedURL: defaults.string(forKey: Self.feedURLDefaultsKey),
            baseFeedURL: feedURLOverride ?? (Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String),
            channel: effectiveChannel)
    }

    var resolvedPublicEDKey: String? {
        AppUpdateSettings.publicEDKey(publicKeyOverride ?? (Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String))
    }

    /// True only when this bundle carries both a valid feed URL and a Sparkle Ed25519 public key.
    var isConfigured: Bool {
        resolvedFeedURLString != nil && resolvedPublicEDKey != nil
    }

    init(
        defaults: UserDefaults = .app,
        feedURLOverride: String? = nil,
        publicKeyOverride: String? = nil
    ) {
        self.defaults = defaults
        self.feedURLOverride = feedURLOverride
        self.publicKeyOverride = publicKeyOverride
        super.init()
        self.driver.owner = self
        if let saved = defaults.string(forKey: Self.automationDefaultsKey),
           let parsed = AppUpdateAutomation(rawValue: saved) {
            self.automation = parsed
        }
        if let savedChannel = defaults.string(forKey: Self.channelDefaultsKey)?.lowercased(),
           let parsedChannel = AppUpdateChannel(rawValue: savedChannel) {
            self.channel = parsedChannel
        }
    }

    deinit {
        deferredStartupWork?.cancel()
        revertToIdleWork?.cancel()
        pathMonitor?.cancel()
        idleTimer?.invalidate()
        for token in idleNotifications {
            NotificationCenter.default.removeObserver(token)
        }
    }

    /// Re-bind to the active UserDefaults suite (e.g. state-dir override in AppDelegate).
    func configure(defaults: UserDefaults) {
        self.defaults = defaults
        if let saved = defaults.string(forKey: Self.automationDefaultsKey),
           let parsed = AppUpdateAutomation(rawValue: saved) {
            self.automation = parsed
        } else {
            self.automation = .download
        }
        if let savedChannel = defaults.string(forKey: Self.channelDefaultsKey)?.lowercased(),
           let parsedChannel = AppUpdateChannel(rawValue: savedChannel) {
            self.channel = parsedChannel
        } else {
            self.channel = .stable
        }
    }

    /// Starts keeping, in the background, the files of the bundle a staged update will replace
    /// (`RetiredBundles.snapshot`), once per install: the Fugue Host of this install may still run
    /// from it. Taken as soon as the update is staged, so quitting rarely waits for it.
    func prepareRunningBundleSnapshot(_ bundle: URL? = nil) {
        guard !keptRunningBundle, let bundle = bundle ?? runningBundle else { return }
        keptRunningBundle = true
        let snapshot = snapshotRunningBundle
        let cancel = runningBundleSnapshotCancel
        runningBundleSnapshot.enter()
        DispatchQueue.global(qos: .utility).async { [group = runningBundleSnapshot] in
            _ = snapshot(bundle) { cancel.isCancelled }
            group.leave()
        }
    }

    /// Sparkle is about to replace the bundle: the snapshot started when the update was staged
    /// (or now) is waited for, at most `runningBundleSnapshotWait`; one not done by then is
    /// stopped and removed, and the update goes on without it. True when it was done in time.
    @discardableResult
    func keepRunningBundleForInstall(_ bundle: URL? = nil, wait: TimeInterval = runningBundleSnapshotWait) -> Bool {
        prepareRunningBundleSnapshot(bundle)
        guard keptRunningBundle else { return false }
        if runningBundleSnapshot.wait(timeout: .now() + wait) == .success { return true }
        runningBundleSnapshotCancel.cancel()
        _ = runningBundleSnapshot.wait(timeout: .now() + 0.5)
        return false
    }

    /// The app is quitting. With an update downloaded and staged, Sparkle replaces the bundle as
    /// soon as this process has exited ("install on quit") without calling
    /// `updater(_:willInstallUpdate:)`: the snapshot is made sure of here, within its time limit.
    func applicationWillTerminate(bundle: URL? = nil) {
        guard Self.installsOnQuit(phase) else { return }
        keepRunningBundleForInstall(bundle)
    }

    /// Whether Sparkle replaces the bundle once the app has quit in `phase`.
    static func installsOnQuit(_ phase: AppUpdatePhase) -> Bool {
        switch phase {
        case .readyToInstall, .installing: return true
        default: return false
        }
    }

    /// Removes, off the main thread, the copies of replaced bundles kept beside this one
    /// (`RetiredBundles`) that no process runs from any more.
    nonisolated static func pruneRetiredBundles() {
        let app = Bundle.main.bundleURL
        guard app.pathExtension == "app" else { return }
        DispatchQueue.global(qos: .utility).async { RetiredBundles.prune(beside: app) }
    }

    /// Starts Sparkle lazily ~4 seconds after app launch so cold start stays snappy and lean,
    /// then performs a silent background check on launch (in addition to the 6-hour schedule).
    func startDeferred() {
        #if DEBUG
        return
        #else
        guard NSClassFromString("XCTestCase") == nil else { return }
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        guard deferredStartupWork == nil else { return }
        Self.pruneRetiredBundles()
        guard isConfigured else { return }
        startNetworkMonitor()
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  let updater = self.ensureSparkleUpdater(startScheduler: true),
                  self.schedulerStarted else {
                return
            }
            self.performLaunchBackgroundCheck(
                sessionInProgress: updater.sessionInProgress,
                canCheckForUpdates: updater.canCheckForUpdates
            ) {
                updater.checkForUpdatesInBackground()
            }
        }
        deferredStartupWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: work)
        #endif
    }

    /// Runs a silent launch-time background check unless a check/update is already underway.
    @discardableResult
    func performLaunchBackgroundCheck(
        sessionInProgress: Bool,
        canCheckForUpdates: Bool,
        triggerBackgroundCheck: () -> Void
    ) -> Bool {
        guard phase == .idle,
              !activeUserInitiated,
              !sessionInProgress,
              canCheckForUpdates else {
            return false
        }
        triggerBackgroundCheck()
        return true
    }

    // MARK: - User Actions

    /// Triggered by App Menu "Check for Updates...", Command Palette, About window, or Settings.
    func checkForUpdates() {
        revertToIdleWork?.cancel()
        noticeDismissed = false

        // If an update is already staged and waiting to restart, surface the ready notice.
        if phase.isReadyToInstall {
            onStatusChanged?()
            return
        }
        // If already checking/downloading/preparing/installing, simply reveal the notice.
        if phase.isBusy {
            onStatusChanged?()
            return
        }
        // If previously paused on hotspot/low-data, treat clicking check as resuming.
        if case .pausedNetwork = phase {
            continueDownload()
            return
        }
        // If an update was already discovered in Notify mode, reveal it immediately.
        if case .available = phase {
            onStatusChanged?()
            return
        }

        activeUserInitiated = true
        guard isConfigured else {
            phase = .error(
                message: L("This build of Fugue has no update feed configured."),
                userInitiated: true
            )
            scheduleRevertToIdle(after: 6)
            return
        }

        #if DEBUG
        phase = .upToDate(version: currentShortVersion, build: currentBuildNumber)
        lastCheckDate = Date()
        scheduleRevertToIdle(after: 4)
        #else
        guard let updater = ensureSparkleUpdater(startScheduler: true) else {
            phase = .error(message: L("Unable to start the update service."), userInitiated: true)
            scheduleRevertToIdle(after: 6)
            return
        }
        if updater.sessionInProgress {
            // A silent background check (e.g. launch check) is already in flight; promote it
            // to visible checking feedback instead of letting Sparkle drop an overlapping session.
            if phase == .idle {
                phase = .checking(userInitiated: true)
            }
            return
        }
        phase = .checking(userInitiated: true)
        updater.checkForUpdates()
        #endif
    }

    func downloadUpdate() {
        guard let reply = updateFoundReply else { return }
        updateFoundReply = nil
        activeUserInitiated = true
        noticeDismissed = false
        phase = .downloading(version: pendingVersion, build: pendingBuild, received: 0, expected: 0)
        reply(.install)
    }

    func continueDownload() {
        downloadUpdate()
    }

    /// `⇧⌘U` or clicking "Relaunch to Update". Saves a one-shot SessionRestore snapshot before relaunch.
    @discardableResult
    func installUpdateNow() -> Bool {
        if let reply = readyToInstallReply {
            readyToInstallReply = nil
            disarmIdleObserver()
            noticeDismissed = false
            phase = .installing(version: pendingVersion, build: pendingBuild)
            onBeforeInstallRelaunch?()
            reply(.install)
            return true
        }
        if case .available = phase {
            downloadUpdate()
            return true
        }
        if case .pausedNetwork = phase {
            continueDownload()
            return true
        }
        return false
    }

    /// `⌥⇧⌘U` ("Relaunch when Idle"; the notice has no button for it). Arms the idle observer and tucks the notice away.
    @discardableResult
    func scheduleRelaunchWhenIdle() -> Bool {
        guard case .readyToInstall(let v, let b, _) = phase else { return false }
        userRequestedIdleInstall = true
        phase = .readyToInstall(version: v, build: b, scheduledOnIdle: true)
        noticeDismissed = true
        armIdleObserver()
        evaluateIdleInstallIfNeeded()
        return true
    }

    func retry() {
        let ack = errorAcknowledgeHandler
        errorAcknowledgeHandler = nil
        ack?()
        phase = .idle
        checkForUpdates()
    }

    func cancelActiveOperation() {
        if let cancel = cancelCheckHandler {
            cancelCheckHandler = nil
            cancel()
        } else if let cancel = downloadCancelHandler {
            downloadCancelHandler = nil
            cancel()
        } else if let reply = updateFoundReply {
            updateFoundReply = nil
            reply(.dismiss)
        } else if let ack = errorAcknowledgeHandler {
            errorAcknowledgeHandler = nil
            ack()
        }
        activeUserInitiated = false
        phase = .idle
        noticeDismissed = false
    }

    /// `⇧⌘.` or clicking `×` on the capsule notice.
    /// Keeps a ready-to-install update staged so the menu bar / `⇧⌘U` can still install it later.
    func dismissNotice() {
        switch phase {
        case .checking:
            cancelActiveOperation()
        case .downloading:
            cancelActiveOperation()
        case .available:
            let reply = updateFoundReply
            updateFoundReply = nil
            reply?(.dismiss)
            phase = .idle
            noticeDismissed = false
        case .pausedNetwork:
            noticeDismissed = true
        case .readyToInstall:
            noticeDismissed = true
        case .upToDate:
            revertToIdleWork?.cancel()
            phase = .idle
            noticeDismissed = false
        case .error:
            let ack = errorAcknowledgeHandler
            errorAcknowledgeHandler = nil
            ack?()
            phase = .idle
            noticeDismissed = false
        case .idle, .preparing, .installing:
            noticeDismissed = true
        }
    }

    // MARK: - Local Control Status Snapshot

    func statusSnapshot() -> [String: Any] {
        var result: [String: Any] = [
            "configured": isConfigured,
            "version": currentShortVersion,
            "build": currentBuildNumber,
            "channel": effectiveChannel.rawValue,
            "feed_url": resolvedFeedURLString ?? "",
            "automation": automation.rawValue,
            "phase": phase.statusKey,
            "notice_visible": visibleNoticePhase != nil,
            "scheduled_on_idle": phase.isScheduledOnIdle,
            "network_expensive": isExpensiveNetwork,
            "network_constrained": isConstrainedNetwork,
        ]
        if let avail = phase.availableVersion { result["available_version"] = avail }
        if let availBuild = phase.availableBuild { result["available_build"] = availBuild }
        if let date = lastCheckDate {
            result["last_check"] = ISO8601DateFormatter().string(from: date)
        }
        return result
    }

    // MARK: - Driver Callbacks (internal for deterministic unit testing)

    func driverDidStartUserCheck(cancel: @escaping () -> Void) {
        revertToIdleWork?.cancel()
        activeUserInitiated = true
        noticeDismissed = false
        cancelCheckHandler = cancel
        phase = .checking(userInitiated: true)
    }

    func driverDidFindUpdate(
        version: String,
        build: String,
        releaseSummary: String?,
        reply: @escaping (SPUUserUpdateChoice) -> Void
    ) {
        revertToIdleWork?.cancel()
        cancelCheckHandler = nil
        lastCheckDate = Date()
        pendingVersion = version
        pendingBuild = build
        pendingReleaseSummary = releaseSummary
        updateFoundReply = reply

        let autoDownload = automation == .download || automation == .install
        if autoDownload {
            if let pauseReason = AppUpdateNetworkPolicy.pauseReason(
                isExpensive: isExpensiveNetwork,
                isConstrained: isConstrainedNetwork,
                userInitiated: activeUserInitiated
            ) {
                noticeDismissed = false
                phase = .pausedNetwork(reason: pauseReason, version: version, build: build)
                return
            }
            updateFoundReply = nil
            // Keep background downloads quiet unless the user initiated the check.
            noticeDismissed = !activeUserInitiated
            phase = .downloading(version: version, build: build, received: 0, expected: 0)
            reply(.install)
        } else {
            noticeDismissed = false
            phase = .available(version: version, build: build, releaseSummary: releaseSummary)
        }
    }

    func driverDidFindNoUpdate(acknowledgement: @escaping () -> Void) {
        cancelCheckHandler = nil
        lastCheckDate = Date()
        let wasUserInitiated = activeUserInitiated
        activeUserInitiated = false
        acknowledgement()
        if wasUserInitiated {
            noticeDismissed = false
            phase = .upToDate(version: currentShortVersion, build: currentBuildNumber)
            scheduleRevertToIdle(after: 4)
        } else {
            phase = .idle
        }
    }

    func driverDidFail(message: String, acknowledgement: @escaping () -> Void) {
        cancelCheckHandler = nil
        downloadCancelHandler = nil
        updateFoundReply = nil
        readyToInstallReply = nil
        disarmIdleObserver()

        let shouldSurface = activeUserInitiated || phase.isBusy
        activeUserInitiated = false
        if shouldSurface {
            errorAcknowledgeHandler = acknowledgement
            noticeDismissed = false
            phase = .error(message: message, userInitiated: true)
        } else {
            acknowledgement()
            phase = .idle
        }
    }

    func driverDidStartDownload(cancel: @escaping () -> Void) {
        cancelCheckHandler = nil
        downloadCancelHandler = cancel
        downloadReceivedBytes = 0
        downloadExpectedBytes = 0
        lastProgressEmitTime = 0
        phase = .downloading(version: pendingVersion, build: pendingBuild, received: 0, expected: 0)
    }

    func driverDidReceiveExpectedLength(_ expected: UInt64) {
        downloadExpectedBytes = expected
        phase = .downloading(
            version: pendingVersion,
            build: pendingBuild,
            received: downloadReceivedBytes,
            expected: downloadExpectedBytes
        )
    }

    func driverDidReceiveBytes(_ delta: UInt64) {
        downloadReceivedBytes &+= delta
        let now = CACurrentMediaTime()
        if now - lastProgressEmitTime >= 0.06 || (downloadExpectedBytes > 0 && downloadReceivedBytes >= downloadExpectedBytes) {
            lastProgressEmitTime = now
            phase = .downloading(
                version: pendingVersion,
                build: pendingBuild,
                received: downloadReceivedBytes,
                expected: downloadExpectedBytes
            )
        }
    }

    func driverDidStartExtracting() {
        downloadCancelHandler = nil
        phase = .preparing(version: pendingVersion, build: pendingBuild, progress: 0)
    }

    func driverDidUpdateExtraction(progress: Double) {
        phase = .preparing(version: pendingVersion, build: pendingBuild, progress: min(1, max(0, progress)))
    }

    func driverDidBecomeReadyToInstall(reply: @escaping (SPUUserUpdateChoice) -> Void) {
        downloadCancelHandler = nil
        readyToInstallReply = reply
        let shouldAutoIdle = automation == .install || userRequestedIdleInstall
        noticeDismissed = false
        phase = .readyToInstall(version: pendingVersion, build: pendingBuild, scheduledOnIdle: shouldAutoIdle)
        prepareRunningBundleSnapshot()
        updateIdleObserverArming()
        if shouldAutoIdle {
            evaluateIdleInstallIfNeeded()
        }
    }

    func driverDidStartInstalling() {
        readyToInstallReply = nil
        disarmIdleObserver()
        noticeDismissed = false
        phase = .installing(version: pendingVersion, build: pendingBuild)
    }

    func driverRequestedFocus() {
        noticeDismissed = false
        onStatusChanged?()
    }

    func driverDidDismissInstallation() {
        cancelCheckHandler = nil
        updateFoundReply = nil
        downloadCancelHandler = nil
        readyToInstallReply = nil
        errorAcknowledgeHandler = nil
        activeUserInitiated = false
        userRequestedIdleInstall = false
        disarmIdleObserver()
        if case .upToDate = phase {
            return
        }
        phase = .idle
        noticeDismissed = false
    }

    // MARK: - Network Path Monitoring

    func updateNetworkConditions(isExpensive: Bool, isConstrained: Bool) {
        isExpensiveNetwork = isExpensive
        isConstrainedNetwork = isConstrained
        if case .pausedNetwork = phase,
           AppUpdateNetworkPolicy.pauseReason(
               isExpensive: isExpensive,
               isConstrained: isConstrained,
               userInitiated: false
           ) == nil,
           let reply = updateFoundReply {
            updateFoundReply = nil
            phase = .downloading(version: pendingVersion, build: pendingBuild, received: 0, expected: 0)
            reply(.install)
        }
    }

    private func startNetworkMonitor() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let expensive = path.isExpensive
            let constrained = path.isConstrained
            DispatchQueue.main.async { [weak self] in
                self?.updateNetworkConditions(isExpensive: expensive, isConstrained: constrained)
            }
        }
        monitor.start(queue: DispatchQueue(label: "local.fugue.updater.network", qos: .utility))
        pathMonitor = monitor
    }

    // MARK: - Idle Auto-Install Observer

    private func updateIdleObserverArming() {
        if phase.isReadyToInstall && (automation == .install || userRequestedIdleInstall) {
            armIdleObserver()
        } else {
            disarmIdleObserver()
        }
    }

    private func armIdleObserver() {
        if idleNotifications.isEmpty {
            let names: [Notification.Name] = [
                NSApplication.didResignActiveNotification,
                NSApplication.didHideNotification,
                NSWindow.didMiniaturizeNotification,
                NSWindow.didExitFullScreenNotification,
            ]
            idleNotifications = names.map { name in
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.evaluateIdleInstallIfNeeded()
                    }
                }
            }
        }
        if idleTimer == nil {
            idleTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.evaluateIdleInstallIfNeeded()
                }
            }
        }
    }

    private func disarmIdleObserver() {
        idleTimer?.invalidate()
        idleTimer = nil
        for token in idleNotifications {
            NotificationCenter.default.removeObserver(token)
        }
        idleNotifications.removeAll()
    }

    @discardableResult
    func evaluateIdleInstallIfNeeded() -> AppUpdateIdleDecision {
        guard let provider = idleStateProvider else {
            return .deferInstall(reason: "noProvider")
        }
        let context = provider()
        let decision = AppUpdateIdlePolicy.evaluate(context)
        if decision == .installNow {
            _ = installUpdateNow()
        }
        return decision
    }

    // MARK: - Sparkle Lifecycle

    @discardableResult
    private func ensureSparkleUpdater(startScheduler: Bool) -> SPUUpdater? {
        if let existing = sparkleUpdater {
            if startScheduler && !schedulerStarted {
                do {
                    try existing.start()
                    schedulerStarted = true
                } catch {
                    NSLog("[FugueUpdater] SPUUpdater.start failed: %@", error.localizedDescription)
                }
            }
            return existing
        }
        let updater = SPUUpdater(
            hostBundle: Bundle.main,
            applicationBundle: Bundle.main,
            userDriver: driver,
            delegate: self
        )
        updater.automaticallyChecksForUpdates = true
        updater.updateCheckInterval = Self.checkIntervalSeconds
        if startScheduler {
            do {
                try updater.start()
                schedulerStarted = true
            } catch {
                NSLog("[FugueUpdater] SPUUpdater.start failed: %@", error.localizedDescription)
            }
        }
        sparkleUpdater = updater
        return updater
    }

    private func scheduleRevertToIdle(after seconds: TimeInterval) {
        revertToIdleWork?.cancel()
        let snapshot = phase
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.phase == snapshot else { return }
            self.phase = .idle
            self.noticeDismissed = false
        }
        revertToIdleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }
}

extension FugueAppUpdater: SPUUpdaterDelegate {
    nonisolated func feedURLString(for updater: SPUUpdater) -> String? {
        MainActor.assumeIsolated {
            resolvedFeedURLString
        }
    }

    /// The bundle Sparkle is about to replace may still be running this install's Fugue Host,
    /// the responsible process of every terminal: keep its files until nothing runs from it
    /// (`RetiredBundles`). Sparkle replaces the bundle only after this app has quit, so the
    /// snapshot is in place first. Without one the update goes on as before.
    @objc(updater:willInstallUpdate:)
    nonisolated func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        let bundle = updater.hostBundle.bundleURL
        MainActor.assumeIsolated { keepRunningBundleForInstall(bundle) }
    }
}
