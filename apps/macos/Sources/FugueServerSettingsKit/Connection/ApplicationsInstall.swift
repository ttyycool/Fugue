import AppKit
import Darwin
import Foundation

// Opening Fugue or Fugue Agents straight from the disk image used to work halfway: the app ran,
// started fugue-server from the image, and the terminals died when the image was ejected; Sparkle
// cannot update a copy there, and a quarantined copy runs from a random read-only path (App
// Translocation). Both apps now check where they run from before anything starts or reaches a
// server, and offer one thing: move the whole install to Applications and open it there.

// MARK: - Where this copy runs from

/// Whether a bundle runs from a place an install cannot live in.
public enum InstallLocation {
    public enum Problem: Equatable, Sendable {
        /// App Translocation: macOS runs a quarantined app the user did not move with Finder
        /// from a read-only mirror at a random path (`…/AppTranslocation/<UUID>/d/…`).
        case translocated
        /// A read-only volume: the mounted disk image.
        case readOnlyVolume
    }

    /// The decision, from the bundle's path and its volume's mount flags (`statfs`'s `f_flags`).
    /// A copy anywhere on a writable volume (the repository's `dist/`, Downloads after Finder
    /// moved it there, a build directory) is left alone.
    public static func problem(bundlePath: String, volumeFlags: UInt32) -> Problem? {
        if isTranslocated(bundlePath) { return .translocated }
        if volumeFlags & UInt32(MNT_RDONLY) != 0 { return .readOnlyVolume }
        return nil
    }

    public static func isTranslocated(_ path: String) -> Bool {
        path.contains("/AppTranslocation/")
    }

    /// The mount flags of the volume `path` is on; 0 when it cannot be read (then nothing is
    /// claimed about it).
    public static func volumeFlags(at path: String) -> UInt32 {
        var info = statfs()
        guard statfs(path, &info) == 0 else { return 0 }
        return info.f_flags
    }

    public static func problem(of bundle: URL) -> Problem? {
        problem(bundlePath: bundle.path, volumeFlags: volumeFlags(at: bundle.path))
    }

    /// Flavours that are meant to run from the build directory and never install themselves:
    /// FugueDebug and Fugue Dev (`local.fugue.debug`, `local.fugue.dev`) and the Fugue Agents,
    /// helper and launcher built with them (`local.fugue.dev.deck`, …). The release Fugue Agents'
    /// `dev.fugue.deck` is not one of them.
    public static func runsFromBuildDirectory(bundleIdentifier: String?) -> Bool {
        guard let identifier = bundleIdentifier else { return false }
        return ["local.fugue.debug", "local.fugue.dev"].contains { identifier == $0 || identifier.hasPrefix($0 + ".") }
    }

    /// Where a translocated bundle really is, from Security's `SecTranslocateCreateOriginalPathForURL`.
    /// The function has no public header, so it is looked up at run time; nil when it is not
    /// there or fails.
    public static func originalURL(ofTranslocated url: URL) -> URL? {
        typealias Original = @convention(c) (CFURL, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Unmanaged<CFURL>?
        guard let security = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY),
              let symbol = dlsym(security, "SecTranslocateCreateOriginalPathForURL") else { return nil }
        let function = unsafeBitCast(symbol, to: Original.self)
        return function(url as CFURL, nil)?.takeRetainedValue() as URL?
    }
}

// MARK: - The plan

/// Moving the install a program was opened from into an Applications folder.
public struct ApplicationsInstall {
    /// The program the user opened: the one that is opened again from the installed copy.
    public enum Program: Equatable, Sendable {
        case terminal
        case deck
    }

    public struct AppInfo: Equatable, Sendable {
        public var identifier: String?
        public var build: String?

        public init(identifier: String?, build: String?) {
            self.identifier = identifier
            self.build = build
        }
    }

    public enum KeepReason: Equatable, Sendable {
        /// Its Terminal app runs: it is not replaced under it. The user updates from inside it.
        case terminalAppRunning
        /// It is a newer build than the one on the disk image.
        case newerBuild
    }

    public enum BlockReason: Equatable, Sendable {
        /// Something else with the app's name sits at the destination.
        case otherAppInTheWay(URL)
        /// Neither Applications folder can be written.
        case noWritableFolder
        /// This program has no Fugue.app around it to install.
        case noInstallAround
    }

    public enum Plan: Equatable, Sendable {
        /// Copy the app to `destination`; `replacing` an older or equal build of the same app.
        case install(destination: URL, replacing: AppInfo?)
        /// An install is at `existing` and stays: open it instead.
        case openExisting(URL, reason: KeepReason)
        case blocked(BlockReason)
    }

    public var fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    public var appInfo: (URL) -> AppInfo? = { url in
        guard let info = FugueInstall.infoOnDisk(of: url) else { return nil }
        return AppInfo(identifier: info["CFBundleIdentifier"] as? String, build: info["CFBundleVersion"] as? String)
    }
    /// Whether the folder can take the app: writable, or missing with a writable parent (the
    /// user's own `~/Applications` often does not exist yet).
    public var canInstallInto: (URL) -> Bool = { folder in
        let fm = FileManager.default
        if fm.fileExists(atPath: folder.path) { return fm.isWritableFile(atPath: folder.path) }
        return fm.isWritableFile(atPath: folder.deletingLastPathComponent().path)
    }
    /// Whether the Terminal app of the install at this place runs from it.
    public var terminalAppRunning: (URL) -> Bool = { FugueInstall.terminalAppIsRunning(of: $0, onlyAt: $0) }

    public init() {}

    /// `/Applications`, then the user's own.
    public static var standardFolders: [URL] {
        [URL(fileURLWithPath: "/Applications", isDirectory: true),
         FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)]
    }

    /// What to do with the app at `source` (the outer `Fugue.app`), given the folders to look in,
    /// in order.
    ///
    /// An install of the same app already in one of them decides first, so a second copy is not
    /// put beside it in the other folder: it is opened as it is while its Terminal app runs or
    /// when it is newer, and replaced otherwise (older or equal) if its folder can be written.
    /// Without one, the app goes to the first folder that can be written; something else with
    /// its name there is never written over.
    public func plan(source: URL, folders: [URL]) -> Plan {
        let ours = appInfo(source)
        func place(in folder: URL) -> URL { folder.appendingPathComponent(source.lastPathComponent, isDirectory: true) }
        for folder in folders {
            let destination = place(in: folder)
            guard fileExists(destination), let existing = appInfo(destination),
                  let identifier = existing.identifier, identifier == ours?.identifier else { continue }
            if terminalAppRunning(destination) { return .openExisting(destination, reason: .terminalAppRunning) }
            if Self.isNewer(existing.build, than: ours?.build) { return .openExisting(destination, reason: .newerBuild) }
            if canInstallInto(folder) { return .install(destination: destination, replacing: existing) }
        }
        guard let folder = folders.first(where: canInstallInto) else { return .blocked(.noWritableFolder) }
        let destination = place(in: folder)
        return fileExists(destination) ? .blocked(.otherAppInTheWay(destination)) : .install(destination: destination, replacing: nil)
    }

    /// Build numbers compare as numbers ("1000" is newer than "999"); a build that says nothing
    /// is not newer than anything.
    static func isNewer(_ build: String?, than other: String?) -> Bool {
        guard let build, !build.isEmpty else { return false }
        guard let other, !other.isEmpty else { return true }
        return build.compare(other, options: .numeric) == .orderedDescending
    }

    /// The bundle to open in the installed copy for the program the user opened.
    public static func programURL(_ program: Program, in app: URL) -> URL {
        switch program {
        case .terminal: return app
        case .deck: return FugueInstall.deckApp(in: app) ?? app.appendingPathComponent(DeckLauncherInstaller.embeddedDeckPath)
        }
    }

    /// The outer `Fugue.app` to install for a program at `bundle`. A translocated program that
    /// was mirrored without the app around it (Fugue Agents alone) is looked up at its real place.
    public static func source(for bundle: URL, original: (URL) -> URL? = InstallLocation.originalURL(ofTranslocated:)) -> URL? {
        if let app = FugueInstall.fugueApp(around: bundle) { return app }
        guard InstallLocation.isTranslocated(bundle.path), let real = original(bundle) else { return nil }
        return FugueInstall.fugueApp(around: real)
    }

    // MARK: Doing it

    public static let quarantineAttribute = "com.apple.quarantine"

    /// Copies the bundle at `source` to `destination` whole: symbolic links stay links and
    /// extended attributes come along, so the code signature (which for scripts and resources
    /// lives in attributes) still verifies. It is copied beside the destination first and then
    /// swapped in, so a half-copied app never shows and an install being replaced is whole until
    /// the new one is.
    ///
    /// The quarantine attribute is then removed from the copy, as LetsMove does and for the same
    /// reasons: the user already opened this very app and answered Gatekeeper's question for it,
    /// and a quarantined app that was not moved by Finder is translocated again on its next
    /// launch, which would bring this prompt straight back.
    public static func copyApp(from source: URL, to destination: URL) throws {
        let fm = FileManager.default
        let folder = destination.deletingLastPathComponent()
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let staging = folder.appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString)")
        do {
            try fm.copyItem(at: source, to: staging)
            removeQuarantine(from: staging)
            if fm.fileExists(atPath: destination.path) {
                _ = try fm.replaceItemAt(destination, withItemAt: staging)
            } else {
                try fm.moveItem(at: staging, to: destination)
            }
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
    }

    /// Removes `com.apple.quarantine` from `root` and everything in it (links themselves, not
    /// what they point at).
    public static func removeQuarantine(from root: URL) {
        removexattr(root.path, quarantineAttribute, XATTR_NOFOLLOW)
        guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil, options: []) else { return }
        for case let file as URL in files {
            removexattr(file.path, quarantineAttribute, XATTR_NOFOLLOW)
        }
    }

    /// Carries out `plan` for the app at `source`: copies it, puts the Fugue Agents launcher beside it
    /// by the launcher installer's rules, and returns the bundle to open for `program`. Nil for
    /// a plan that installs nothing and opens nothing.
    @discardableResult
    public static func carryOut(_ plan: Plan, source: URL, program: Program,
                                launcherDefaults: (URL) -> UserDefaults = { DeckLauncherInstaller.sharedDefaults(forInstall: $0) }) throws -> URL? {
        switch plan {
        case .install(let destination, _):
            try copyApp(from: source, to: destination)
            DeckLauncherInstaller.run(app: destination, defaults: launcherDefaults(destination))
            return programURL(program, in: destination)
        case .openExisting(let existing, _):
            return programURL(program, in: existing)
        case .blocked:
            return nil
        }
    }
}

// MARK: - The prompt

/// What the alert says for a plan.
public struct ApplicationsInstallMessage: Equatable, Sendable {
    public var title: String
    public var detail: String
    /// The button that goes ahead; nil when all there is to do is quit.
    public var proceed: String?
    public var quit: String

    public static func message(for plan: ApplicationsInstall.Plan, problem: InstallLocation.Problem,
                               program: ApplicationsInstall.Program, appName: String, home: String = NSHomeDirectory()) -> ApplicationsInstallMessage {
        let opened = program == .deck ? "Fugue Agents" : appName
        func shown(_ url: URL) -> String {
            let path = url.path
            return !home.isEmpty && home != "/" && path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
        }
        let whereItIs = problem == .translocated
            ? SL(format: "%@ was opened from where it was downloaded, and macOS runs it from a temporary read-only copy.", opened)
            : SL(format: "%@ was opened from its disk image.", opened)
        // Chinese sentences follow each other without a space.
        func joined(_ first: String, _ second: String) -> String { SL(format: "%1$@ %2$@", first, second) }
        switch plan {
        case .install(let destination, let replacing):
            var detail = joined(whereItIs, SL(format: "It has to be in an Applications folder to keep its terminals running and to update itself. %@ and Fugue Agents will be copied to %@ and opened from there.", appName, shown(destination.deletingLastPathComponent())))
            if let build = replacing?.build, !build.isEmpty {
                detail += "\n\n" + SL(format: "This replaces the %@ that is there now (build %@).", appName, build)
            } else if replacing != nil {
                detail += "\n\n" + SL(format: "This replaces the %@ that is there now.", appName)
            }
            return ApplicationsInstallMessage(title: SL(format: "Move %@ to Applications?", appName), detail: detail,
                                              proceed: SL("Move to Applications and Open"), quit: SL("Quit"))
        case .openExisting(let existing, .terminalAppRunning):
            return ApplicationsInstallMessage(
                title: SL(format: "%@ is already installed and running", appName),
                detail: joined(whereItIs, SL(format: "The %@ in %@ is running, so it was not replaced. To update it, use Check for Updates in %@.",
                                             appName, shown(existing.deletingLastPathComponent()), appName)),
                proceed: SL(format: "Open %@", opened), quit: SL("Quit"))
        case .openExisting(let existing, .newerBuild):
            return ApplicationsInstallMessage(
                title: SL(format: "A newer %@ is already installed", appName),
                detail: joined(whereItIs, SL(format: "The %@ in %@ is newer than this one and stays as it is.",
                                             appName, shown(existing.deletingLastPathComponent()))),
                proceed: SL(format: "Open %@", opened), quit: SL("Quit"))
        case .blocked(.otherAppInTheWay(let other)):
            return ApplicationsInstallMessage(
                title: SL(format: "%@ cannot be moved to Applications", appName),
                detail: joined(whereItIs, SL(format: "Another app is in the way at %@. Move it away, then open %@ again.", shown(other), opened)),
                proceed: nil, quit: SL("Quit"))
        case .blocked(.noWritableFolder):
            return ApplicationsInstallMessage(
                title: SL(format: "%@ cannot be moved to Applications", appName),
                detail: joined(whereItIs, SL(format: "Neither Applications folder can be written. Drag %@ into Applications in Finder, then open it there.", appName)),
                proceed: nil, quit: SL("Quit"))
        case .blocked(.noInstallAround):
            return ApplicationsInstallMessage(
                title: SL(format: "%@ cannot run from here", opened),
                detail: joined(whereItIs, SL("Fugue Agents comes with Fugue. Drag Fugue into Applications in Finder, then open Fugue Agents there.")),
                proceed: nil, quit: SL("Quit"))
        }
    }
}

/// The check both apps make first thing at launch, and the one alert it can lead to.
public enum ApplicationsInstallPrompt {
    /// Whether this launch is checked at all: never under XCTest, never for a debug build or a
    /// flavour that runs from its build directory.
    public static func applies(isDebugBuild: Bool, bundleIdentifier: String?, underXCTest: Bool) -> Bool {
        !underXCTest && !isDebugBuild && !InstallLocation.runsFromBuildDirectory(bundleIdentifier: bundleIdentifier)
    }

    /// Returns at once when this copy runs from a normal place. Otherwise it shows the alert,
    /// does what the user chose (copy to Applications and open that copy, open the copy already
    /// there, or quit) and ends this process: there is no "run from here anyway".
    ///
    /// Call it before anything starts or reaches a server.
    ///
    /// - Parameter language: asked only when an alert is shown.
    @MainActor
    public static func runIfNeeded(program: ApplicationsInstall.Program, isDebugBuild: Bool, bundle: URL = Bundle.main.bundleURL,
                                   language: () -> ServerSettingsLanguage = { ServerSettingsLanguage.resolve() }) {
        guard applies(isDebugBuild: isDebugBuild, bundleIdentifier: Bundle.main.bundleIdentifier,
                      underXCTest: NSClassFromString("XCTestCase") != nil),
              let problem = InstallLocation.problem(of: bundle) else { return }
        ServerSettingsLocalization.language = language()
        let installer = ApplicationsInstall()
        let source = ApplicationsInstall.source(for: bundle)
        let plan = source.map { installer.plan(source: $0, folders: ApplicationsInstall.standardFolders) } ?? .blocked(.noInstallAround)
        let appName = source?.deletingPathExtension().lastPathComponent ?? "Fugue"
        let message = ApplicationsInstallMessage.message(for: plan, problem: problem, program: program, appName: appName)

        let app = NSApplication.shared
        if app.activationPolicy() == .prohibited { app.setActivationPolicy(.regular) }
        app.activate(ignoringOtherApps: true)
        guard ask(message), let source else { exit(0) }
        do {
            if let open = try ApplicationsInstall.carryOut(plan, source: source, program: program) {
                // Opened once this process is gone, so the installed copy is the one that comes
                // forward, and without this process's `FUGUE_*` environment.
                AppRelaunch.command(bundle: open, waitingFor: getpid(), activate: true).spawn()
            }
        } catch {
            let failed = NSAlert()
            failed.alertStyle = .warning
            failed.messageText = SL(format: "%@ could not be moved to Applications", appName)
            failed.informativeText = error.localizedDescription
            failed.addButton(withTitle: SL("Quit"))
            failed.runModal()
        }
        exit(0)
    }

    /// True when the user chose to go ahead.
    @MainActor
    private static func ask(_ message: ApplicationsInstallMessage) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = message.title
        alert.informativeText = message.detail
        if let proceed = message.proceed { alert.addButton(withTitle: proceed) }
        alert.addButton(withTitle: message.quit)
        let answer = alert.runModal()
        return message.proceed != nil && answer == .alertFirstButtonReturn
    }
}
