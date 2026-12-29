import AppKit
import Foundation
import FugueUpdateKit
import Network
import Sparkle

/// One update cycle for one `Fugue.app`: Sparkle's updater pointed at that bundle (as Sparkle's
/// own `sparkle-cli` does), this object as its user driver, answering every question Sparkle
/// would put to a person, and as its delegate.
///
/// How the install happens without anything on screen: while the Terminal app is not running,
/// Sparkle's installer finds nothing to wait for and replaces the bundle as soon as the archive
/// is verified. It is never told to relaunch anything, and it is never asked to show progress
/// (both are only requested by an "install and relaunch" answer, which this never gives).
@MainActor
final class HeadlessUpdateRun: NSObject {
    private let arguments: HeadlessUpdateArguments
    private var hostIdentifier = ""
    private var settings = AppUpdateSettings()
    private var action = HeadlessUpdateAction.check
    private var currentVersion: String?
    private var currentBuild: String?

    private var updater: SPUUpdater?
    private var lock: HeadlessUpdateLock?
    private var pathMonitor: NWPathMonitor?
    private var terminalWatch: Timer?

    /// The update the feed offers, once known.
    private var found: (version: String, build: String)?
    private var deferral: HeadlessUpdateDeferral?
    private var installed = false
    private var cancelDownload: (() -> Void)?
    private var finished = false
    private var keptRunningBundle = false

    init(arguments: HeadlessUpdateArguments) {
        self.arguments = arguments
    }

    func start() {
        let appURL = URL(fileURLWithPath: arguments.appPath).standardizedFileURL
        guard appURL.pathExtension == "app", let bundle = Bundle(url: appURL), let identifier = bundle.bundleIdentifier else {
            return finish(.failed("not an app bundle: \(appURL.path)"))
        }
        hostIdentifier = identifier
        // Copies kept by earlier updates for programs that ran from the bundle they replaced.
        RetiredBundles.prune(beside: appURL)
        let info = bundle.infoDictionary ?? [:]
        currentVersion = info["CFBundleShortVersionString"] as? String
        currentBuild = info["CFBundleVersion"] as? String

        // The Terminal app's settings, from its defaults domain and its Info.plist.
        let defaults = UserDefaults(suiteName: identifier)
        settings = AppUpdateSettings(defaultsValue: { defaults?.string(forKey: $0) }, infoDictionary: info)
        guard settings.isConfigured else { return finish(outcome(.notConfigured)) }
        action = HeadlessUpdatePolicy.action(mode: arguments.mode, automation: settings.automation)

        var lockAcquired = false
        switch HeadlessUpdateLock.acquire(identifier: identifier) {
        case .acquired(let held):
            lock = held
            lockAcquired = true
        case .busy:
            break
        case .unavailable(let why):
            return finish(.failed("cannot lock: \(why)"))
        }

        let updater = SPUUpdater(hostBundle: bundle, applicationBundle: bundle, userDriver: self, delegate: self)
        let context = HeadlessUpdatePolicy.StartContext(
            action: action,
            terminalRunning: terminalIsRunning,
            lockAcquired: lockAcquired,
            lastCheck: updater.lastUpdateCheckDate,
            now: Date(),
            ignoresLastCheck: arguments.force || HeadlessUpdatePolicy.isUserInitiated(mode: arguments.mode),
            needsAuthorization: action == .install && Self.replacingNeedsAuthorization(bundlePath: appURL.path))
        if let refusal = HeadlessUpdatePolicy.refusalToStart(context) {
            var result = outcome(.deferred)
            result.reason = refusal.reason
            result.retryAfter = refusal.retryAfter.map { Int($0.rounded(.up)) }
            return finish(result)
        }

        let limit = HeadlessUpdatePolicy.timeout(for: action, requested: arguments.timeout)
        DispatchQueue.main.asyncAfter(deadline: .now() + limit) { [weak self] in
            MainActor.assumeIsolated { self?.timedOut(after: limit) }
        }
        if action == .install, !HeadlessUpdatePolicy.isUserInitiated(mode: arguments.mode) {
            let monitor = NWPathMonitor()
            monitor.start(queue: DispatchQueue(label: "local.fugue.updater.network", qos: .utility))
            pathMonitor = monitor
        }

        self.updater = updater
        do {
            try updater.start()
        } catch {
            return finish(.failed(Self.describe(error)))
        }
        // Asked in the same turn of the run loop, a check replaces the cycle Sparkle would start
        // by itself (its permission prompt and its own schedule): this process makes one check.
        switch action {
        case .check: updater.checkForUpdateInformation()
        case .install: updater.checkForUpdatesInBackground()
        }
    }

    // MARK: What the run knows

    /// Whether the Terminal app runs: any process of the install's identifier, wherever its bundle
    /// is, since they all share the defaults domain Sparkle keeps its state in.
    private var terminalIsRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: hostIdentifier).filter { !$0.isTerminated }.isEmpty
    }

    /// Whether Sparkle would ask for an administrator's password to replace the bundle: it does
    /// when the bundle or its folder is not writable, or when the bundle belongs to another user
    /// (the new bundle gets the old one's owner, which only root can set; a group it cannot set,
    /// Sparkle lets pass). Checked first, because that prompt is a window.
    static func replacingNeedsAuthorization(bundlePath: String, user: uid_t = geteuid()) -> Bool {
        let files = FileManager.default
        let folder = (bundlePath as NSString).deletingLastPathComponent
        guard files.isWritableFile(atPath: bundlePath), files.isWritableFile(atPath: folder),
              let owner = (try? files.attributesOfItem(atPath: bundlePath))?[.ownerAccountID] as? NSNumber else { return true }
        return user != 0 && owner.uint32Value != user
    }

    private func outcome(_ kind: HeadlessUpdateOutcome.Kind) -> HeadlessUpdateOutcome {
        HeadlessUpdateOutcome(kind, currentVersion: currentVersion, currentBuild: currentBuild,
                              version: found?.version, build: found?.build)
    }

    private func noteFound(_ item: SUAppcastItem) {
        let build = item.versionString
        let version = item.displayVersionString
        found = (version.isEmpty ? build : version, build)
    }

    static func describe(_ error: Error) -> String {
        let error = error as NSError
        var text = "\(error.domain) \(error.code): \(error.localizedDescription)"
        if let reason = error.localizedFailureReason, !reason.isEmpty { text += " (\(reason))" }
        return text
    }

    // MARK: Ending

    /// What the finished cycle amounts to.
    private func conclude(error: Error?) {
        if installed { return finish(outcome(.installed)) }
        if let deferral {
            var result = outcome(.deferred)
            result.reason = deferral
            return finish(result)
        }
        if let error {
            let error = error as NSError
            if error.domain == SUSparkleErrorDomain, error.code == Int(SUError.noUpdateError.rawValue) {
                return finish(outcome(.upToDate))
            }
            var result = outcome(.failed)
            result.error = Self.describe(error)
            return finish(result)
        }
        if found == nil { return finish(outcome(.upToDate)) }
        if action == .check { return finish(outcome(.available)) }
        var result = outcome(.failed)
        result.error = "the update cycle ended without installing"
        finish(result)
    }

    private func timedOut(after limit: TimeInterval) {
        var result = outcome(.failed)
        result.error = "timed out after \(Int(limit)) s"
        finish(result)
    }

    /// Prints the outcome and ends the process, once.
    private func finish(_ outcome: HeadlessUpdateOutcome) {
        guard !finished else { return }
        finished = true
        terminalWatch?.invalidate()
        pathMonitor?.cancel()
        // Sparkle's bookkeeping (the time of this check) is in the install's defaults domain.
        if !hostIdentifier.isEmpty { CFPreferencesAppSynchronize(hostIdentifier as CFString) }
        FileHandle.standardOutput.write(Data((outcome.line + "\n").utf8))
        lock?.release()
        exit(outcome.exitCode)
    }
}

// MARK: - Sparkle's questions

extension HeadlessUpdateRun: SPUUserDriver {
    func show(_ request: SPUUpdatePermissionRequest) async -> SUUpdatePermissionResponse {
        // Not asked in a run like this one; the Terminal app's answer, should it ever be.
        SUUpdatePermissionResponse(automaticUpdateChecks: true, sendSystemProfile: false)
    }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {}

    func showUpdateFound(with appcastItem: SUAppcastItem, state: SPUUserUpdateState,
                         reply: @escaping (SPUUserUpdateChoice) -> Void) {
        noteFound(appcastItem)
        if appcastItem.isInformationOnlyUpdate {
            deferral = .needsTerminal
            return reply(.dismiss)
        }
        if state.stage == .installing {
            // An installer another session started is at work (it waits for the Terminal app to
            // quit, or is replacing the bundle right now): left alone.
            deferral = .installInProgress
            return reply(.dismiss)
        }
        let path = pathMonitor?.currentPath
        if let refusal = HeadlessUpdatePolicy.refusalToDownload(
            terminalRunning: terminalIsRunning,
            isExpensive: path?.isExpensive ?? false,
            isConstrained: path?.isConstrained ?? false,
            userInitiated: HeadlessUpdatePolicy.isUserInitiated(mode: arguments.mode)) {
            deferral = refusal
            return reply(.dismiss)
        }
        reply(.install)
    }

    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}

    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: any Error) {}

    func showUpdateNotFoundWithError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        acknowledgement()
    }

    func showUpdaterError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        acknowledgement()
    }

    func showDownloadInitiated(cancellation: @escaping () -> Void) {
        // The Terminal app may be opened while the archive comes in: stop then, its updater
        // takes over.
        cancelDownload = cancellation
        terminalWatch = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.terminalIsRunning, let cancel = self.cancelDownload else { return }
                self.cancelDownload = nil
                self.terminalWatch?.invalidate()
                self.deferral = .terminalRunning
                cancel()
            }
        }
    }

    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {}

    func showDownloadDidReceiveData(ofLength length: UInt64) {}

    func showDownloadDidStartExtractingUpdate() {
        cancelDownload = nil
        terminalWatch?.invalidate()
    }

    func showExtractionReceivedProgress(_ progress: Double) {}

    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        // Sparkle asks only when its installer found the Terminal app running and waits for it
        // to quit. "Skip" here cancels the installer and discards the archive (it does not mark
        // the version as skipped): the Terminal app's own updater then starts from a clean state,
        // instead of finding an installer that would quit and relaunch the app at its next check.
        if let refusal = HeadlessUpdatePolicy.refusalToInstall(terminalRunning: terminalIsRunning) {
            deferral = refusal
            return reply(.skip)
        }
        // It quit in the meantime: the installer saw that and is replacing the bundle.
        deferral = .installInProgress
        reply(.dismiss)
    }

    func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool,
                              retryTerminatingApplication: @escaping () -> Void) {}

    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        installed = true
        acknowledgement()
    }

    func dismissUpdateInstallation() {}
}

// The selectors are spelled out: Sparkle asks an optional delegate method only when the object
// answers to it, and a Swift name that is slightly off would go unnoticed.
extension HeadlessUpdateRun: SPUUpdaterDelegate {
    @objc(feedURLStringForUpdater:)
    func feedURLString(for updater: SPUUpdater) -> String? {
        settings.feedURLString
    }

    @objc(updaterShouldPromptForPermissionToCheckForUpdates:)
    func updaterShouldPromptForPermissionToCheck(forUpdates updater: SPUUpdater) -> Bool {
        false
    }

    @objc(updaterShouldRelaunchApplication:)
    func updaterShouldRelaunchApplication(_ updater: SPUUpdater) -> Bool {
        false
    }

    @objc(updater:shouldDownloadReleaseNotesForUpdate:)
    func updater(_ updater: SPUUpdater, shouldDownloadReleaseNotesForUpdate updateItem: SUAppcastItem) -> Bool {
        false
    }

    /// Only an archive that replaces the app is installed here: an installer package asks for a
    /// password and may show its own windows.
    @objc(updater:shouldProceedWithUpdate:updateCheck:error:)
    func updater(_ updater: SPUUpdater, shouldProceedWithUpdate updateItem: SUAppcastItem,
                 updateCheck: SPUUpdateCheck) throws {
        guard updateCheck != .updateInformation, updateItem.installationType != "application" else { return }
        noteFound(updateItem)
        deferral = .needsTerminal
        throw NSError(domain: "FugueUpdater", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "The update is an installer package (\(updateItem.installationType)), which is left to the Terminal app.",
        ])
    }

    /// With the Terminal app closed Sparkle installs right after the download, waiting for
    /// nothing, while the install's Fugue Host may still run from the bundle it replaces: keep
    /// that bundle's files until nothing runs from it (`RetiredBundles`). Without a snapshot the
    /// update goes on as before.
    @objc(updater:didDownloadUpdate:)
    func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) {
        guard action == .install, !keptRunningBundle else { return }
        keptRunningBundle = true
        RetiredBundles.snapshot(updater.hostBundle.bundleURL)
    }

    @objc(updater:didFindValidUpdate:)
    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        noteFound(item)
    }

    @objc(updater:didFinishUpdateCycleForUpdateCheck:error:)
    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        // Sparkle goes on to plan its next check after this returns; the run ends first.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.conclude(error: error) }
        }
    }
}
