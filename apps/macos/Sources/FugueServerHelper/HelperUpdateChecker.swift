import AppKit
import FugueServerSettingsKit
import FugueUpdateKit

/// Keeps the install current while the Terminal app is closed. Updates are one Sparkle feed for
/// the whole `Fugue.app` and only the Terminal app runs Sparkle, so an install whose Terminal is
/// never opened (Fugue Agents alone, or the server for a phone) would never update. This helper
/// is alive whenever the server is: a few minutes after it starts, and every few hours after,
/// it runs the headless updater (`Contents/Helpers/FugueUpdater`, `apps/macos/Sources/FugueUpdater`) as a
/// child process, but only while the Terminal app is not running, and reads the one line it
/// prints (`HeadlessUpdateOutcome`).
///
/// The updater is a separate program on purpose: whatever happens to it (missing, crashing,
/// hanging), this helper only ever sees "no update". After an install, the programs notice the
/// replaced bundle on their own (`InstallFreshness.swift`); nothing is relaunched from here.
///
/// With the Terminal's "Notify" setting the updater only says an update exists: `menuItems()`
/// then offers it ("Fugue x.y is available", "Install Update").
@MainActor
final class HelperUpdateChecker: NSObject {
    static let shared = HelperUpdateChecker()

    /// The update the last run found and did not install; nil when there is none to offer.
    private(set) var offered: HeadlessUpdateOutcome.OfferedUpdate?
    /// True while a run the user asked for ("Install Update") is at work.
    private(set) var installing = false
    /// How the last finished run ended.
    private(set) var lastOutcome: HeadlessUpdateOutcome?

    private var fugueApp: URL?
    private var hostIdentifier: String?
    private var timer: Timer?
    private var process: Process?

    /// Starts the timer; called once, from `applicationDidFinishLaunching`. Without an install
    /// around this helper (`swift run`), or without the updater in it, nothing ever runs.
    func start(fugueApp: URL?) {
        guard timer == nil, let fugueApp, let identifier = Bundle(url: fugueApp)?.bundleIdentifier,
              Self.updater(in: fugueApp) != nil else { return }
        self.fugueApp = fugueApp
        hostIdentifier = identifier
        schedule(after: HeadlessUpdateSchedule.firstDelay)
    }

    // MARK: Menu

    /// The rows for the helper's menu, empty when there is nothing to say: the update on offer
    /// with "Install Update", or the install in progress. Call it from `menuNeedsUpdate` and add
    /// the rows (and a separator) where they belong. Nothing is offered while the Terminal app
    /// runs: it shows its own update notice then.
    func menuItems() -> [NSMenuItem] {
        guard let offered, !terminalIsRunning else { return [] }
        let title = NSMenuItem(title: String(format: Self.text(installing ? .installing : .available), offered.version),
                               action: nil, keyEquivalent: "")
        title.isEnabled = false
        guard !installing else { return [title] }
        let install = NSMenuItem(title: Self.text(.install), action: #selector(installUpdate(_:)), keyEquivalent: "")
        install.target = self
        install.isEnabled = process == nil
        return [title, install]
    }

    /// "Install Update": installs what was found now, whatever the automation setting, the time
    /// of the last check or the network.
    @objc func installUpdate(_ sender: Any?) {
        guard process == nil, offered != nil else { return }
        installing = true
        run(mode: .install) { [weak self] _ in self?.installing = false }
    }

    private enum Text { case available, install, installing }

    /// This file's three strings, in the settings language (the helper's other strings are in the
    /// shared table, `SL()`).
    private static func text(_ text: Text) -> String {
        let chinese = ServerSettingsLocalization.language == .simplifiedChinese
        switch text {
        case .available: return chinese ? "Fugue %@ 可更新" : "Fugue %@ is available"
        case .install: return chinese ? "安装更新" : "Install Update"
        case .installing: return chinese ? "正在安装 Fugue %@…" : "Installing Fugue %@…"
        }
    }

    // MARK: Running the updater

    static func updater(in app: URL) -> URL? {
        let url = app.appendingPathComponent("Contents/Helpers/FugueUpdater")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    private var terminalIsRunning: Bool {
        guard let hostIdentifier else { return false }
        return !NSRunningApplication.runningApplications(withBundleIdentifier: hostIdentifier).filter { !$0.isTerminated }.isEmpty
    }

    private func schedule(after delay: TimeInterval) {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.timerFired() }
        }
    }

    private func timerFired() {
        // While the Terminal app runs, its own updater is in charge; a run already at work
        // (one the user asked for) is not doubled.
        guard process == nil, !terminalIsRunning else {
            return schedule(after: HeadlessUpdateSchedule.delay(after: nil))
        }
        run(mode: .auto) { [weak self] outcome in
            // An install without a feed (a local build) stays so until it is replaced, and this
            // helper restarts then.
            guard outcome.kind != .notConfigured else { return }
            self?.schedule(after: HeadlessUpdateSchedule.delay(after: outcome))
        }
    }

    /// Runs the updater once and hands its outcome to `completion` on the main actor. Every
    /// failure to run it is an outcome too ("failed").
    private func run(mode: HeadlessUpdateMode, completion: @escaping @MainActor (HeadlessUpdateOutcome) -> Void) {
        guard let fugueApp, let updater = Self.updater(in: fugueApp) else {
            return finished(.failed("no updater in the install"), completion)
        }
        process = HeadlessUpdateProcess.run(
            updater: updater, arguments: HeadlessUpdateArguments(appPath: fugueApp.path, mode: mode)
        ) { [weak self] outcome in
            Task { @MainActor in self?.finished(outcome, completion) }
        }
    }

    private func finished(_ outcome: HeadlessUpdateOutcome, _ completion: @MainActor (HeadlessUpdateOutcome) -> Void) {
        process = nil
        lastOutcome = outcome
        switch outcome.kind {
        case .available, .upToDate, .installed, .notConfigured:
            offered = outcome.offeredUpdate
        case .deferred:
            // "Not now" says nothing new about what the feed offers, unless it names an update.
            if let update = outcome.offeredUpdate { offered = update }
        case .failed:
            break
        }
        completion(outcome)
    }
}
