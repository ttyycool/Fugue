import Darwin
import Foundation

/// Keeps "Fugue Agents.app" beside Fugue.app in Applications.
///
/// Fugue Agents ships inside Fugue.app (`Contents/Applications/Fugue Agents.app`) and is updated
/// with it. The DMG also carries a small launcher, "Fugue Agents.app", that opens the embedded
/// app, so it has its own icon in Applications, Launchpad and Spotlight. Users who get it through a
/// Sparkle update never see the DMG, so Fugue copies the launcher it carries
/// (`Contents/Helpers/Fugue Agents Launcher.app`) into the Applications folder it runs from.
///
/// It only ever adds or updates its own launcher: a "Fugue Agents.app" that is not the launcher
/// (another bundle identifier) is left alone, and once the launcher has been there, removing it
/// is the user's choice and Fugue does not put it back.
///
/// Fugue Agents was called Fugue Deck before. The launcher an older Fugue put in Applications,
/// "Fugue Deck.app", opens `Contents/Applications/Fugue Deck.app`, which an updated install no
/// longer has. When that old launcher is ours (the launcher's bundle identifier), the current
/// launcher takes its place as "Fugue Agents.app" and the old one goes to the Trash. A
/// "Fugue Deck.app" with another identifier is never touched. "The launcher has been here" carries
/// over: it does not matter under which name it was.
///
/// The Terminal app, the "Fugue Server" menu bar helper and Fugue Agents each run it at launch,
/// since any of them may be the first to start after an update; the prompt that moves a copy
/// opened from the disk image into Applications (`ApplicationsInstall`) runs it for the copy it
/// installed. A run holds a lock on the Applications folder (`flock` on the folder itself, no file
/// is written for it), so two programs starting together take turns and the second finds the work
/// done.
public struct DeckLauncherInstaller {
    public static let bundledLauncherPath = "Contents/Helpers/Fugue Agents Launcher.app"
    /// Where an install built before the rename carries the launcher.
    public static let legacyBundledLauncherPath = "Contents/Helpers/Fugue Deck Launcher.app"
    public static let embeddedDeckPath = "Contents/Applications/Fugue Agents.app"
    public static let installedName = "Fugue Agents.app"
    /// The launcher's name in Applications before the rename.
    public static let legacyInstalledName = "Fugue Deck.app"
    public static let revisionKey = "FugueDeckLauncherRevision"
    /// Applications folders where the launcher has been in place once, under either name.
    public static let seenDefaultsKey = "FugueDeckLauncherSeenIn"

    public enum Decision: Equatable, Sendable {
        case install
        case update
        /// Our launcher under its old name ("Fugue Deck.app") goes; the current launcher takes its
        /// place first, unless an up-to-date one is already there.
        case migrate
        case skip(Reason)
    }

    public enum Reason: Equatable, Sendable {
        case notInApplications, translocated, noEmbeddedDeck, noBundledLauncher
        case upToDate, notOurs, removedByUser
    }

    public struct BundleInfo: Equatable, Sendable {
        public var identifier: String?
        public var revision: Int

        public init(identifier: String?, revision: Int) {
            self.identifier = identifier
            self.revision = revision
        }
    }

    public var fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    public var bundleInfo: (URL) -> BundleInfo? = { url in
        guard let plist = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist")) else { return nil }
        return BundleInfo(identifier: plist["CFBundleIdentifier"] as? String,
                          revision: (plist[DeckLauncherInstaller.revisionKey] as? NSNumber)?.intValue ?? 0)
    }
    /// How the old launcher is taken away: to the Trash, else deleted.
    public var discard: (URL) throws -> Void = DeckLauncherInstaller.moveToTrash

    public init() {}

    public func target(for app: URL) -> URL {
        app.deletingLastPathComponent().appendingPathComponent(Self.installedName)
    }

    /// Where an older Fugue put the launcher.
    public func legacyTarget(for app: URL) -> URL {
        app.deletingLastPathComponent().appendingPathComponent(Self.legacyInstalledName)
    }

    /// The Fugue Agents the install carries, under its current name first.
    public func embeddedDeck(in app: URL) -> URL? {
        FugueInstall.deckRelativePaths.lazy.map { app.appendingPathComponent($0) }.first { fileExists($0) }
    }

    /// The launcher the install carries, under its current name first.
    public func bundledLauncher(in app: URL) -> URL? {
        [Self.bundledLauncherPath, Self.legacyBundledLauncherPath].lazy.map { app.appendingPathComponent($0) }.first { fileExists($0) }
    }

    /// Where "the launcher has been here" is remembered: the Terminal app's own preferences,
    /// whichever program of the install asks (Fugue Agents and the helper have domains of their
    /// own).
    public static func sharedDefaults(forInstall app: URL, ownIdentifier: String? = Bundle.main.bundleIdentifier) -> UserDefaults {
        guard let domain = sharedDefaultsDomain(forInstall: app, ownIdentifier: ownIdentifier) else { return .standard }
        return UserDefaults(suiteName: domain) ?? .standard
    }

    /// The preferences domain to open for that; nil when it is this program's own.
    static func sharedDefaultsDomain(forInstall app: URL, ownIdentifier: String?) -> String? {
        guard let terminal = FugueInstall.terminalBundleIdentifier(of: app), terminal != ownIdentifier else { return nil }
        return terminal
    }

    /// What to do for the Fugue.app at `app`; `seen` says whether the launcher was in this
    /// Applications folder before.
    public func decide(app: URL, seen: Bool) -> Decision {
        let folder = app.deletingLastPathComponent()
        guard folder.lastPathComponent == "Applications" else { return .skip(.notInApplications) }
        guard !app.path.contains("/AppTranslocation/") else { return .skip(.translocated) }
        guard embeddedDeck(in: app) != nil else { return .skip(.noEmbeddedDeck) }
        guard let bundled = bundledLauncher(in: app), let ours = bundleInfo(bundled) else { return .skip(.noBundledLauncher) }
        let target = target(for: app)
        let legacy = legacyTarget(for: app)
        // Only a bundle that says it is our launcher counts: nothing without an identifier.
        let legacyIsOurs = ours.identifier != nil && fileExists(legacy) && bundleInfo(legacy)?.identifier == ours.identifier
        if fileExists(target) {
            guard let installed = bundleInfo(target), installed.identifier == ours.identifier else { return .skip(.notOurs) }
            if legacyIsOurs { return .migrate }
            return installed.revision < ours.revision ? .update : .skip(.upToDate)
        }
        if legacyIsOurs { return .migrate }
        return seen ? .skip(.removedByUser) : .install
    }

    /// Whether our launcher is in place under its current name and at least as new as the one the
    /// install carries.
    public func launcherIsCurrent(app: URL) -> Bool {
        guard let bundled = bundledLauncher(in: app), let ours = bundleInfo(bundled) else { return false }
        let target = target(for: app)
        guard fileExists(target), let installed = bundleInfo(target), installed.identifier == ours.identifier else { return false }
        return installed.revision >= ours.revision
    }

    /// At launch of a program of the install (the Terminal app, the menu bar helper, Fugue
    /// Agents): runs the installer for the Fugue.app at `app` a few seconds later, off the main
    /// thread, with the seen-flag in the Terminal app's preferences. Nothing under XCTest.
    public static func runSoon(app: URL?) {
        guard let app, NSClassFromString("XCTestCase") == nil else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3) {
            run(app: app, defaults: sharedDefaults(forInstall: app))
        }
    }

    /// Adds, updates or renames the launcher beside the Fugue.app at `app`. Call off the main
    /// thread.
    @discardableResult
    public static func run(app: URL = Bundle.main.bundleURL,
                           defaults: UserDefaults = .standard,
                           installer: DeckLauncherInstaller = DeckLauncherInstaller()) -> Decision {
        let applications = app.deletingLastPathComponent()
        return withLock(on: applications) {
            let folder = applications.standardizedFileURL.path
            var seenIn = defaults.stringArray(forKey: seenDefaultsKey) ?? []
            let decision = installer.decide(app: app, seen: seenIn.contains(folder))
            let target = installer.target(for: app)
            switch decision {
            case .install, .update, .migrate:
                do {
                    if decision != .migrate || !installer.launcherIsCurrent(app: app) {
                        guard let bundled = installer.bundledLauncher(in: app) else { return decision }
                        try copyLauncher(from: bundled, to: target)
                    }
                    if decision == .migrate {
                        let legacy = installer.legacyTarget(for: app)
                        try installer.discard(legacy)
                        NSLog("[Fugue] replaced %@ with %@", legacy.path, target.path)
                    } else {
                        NSLog("[Fugue] %@ %@", decision == .install ? "added" : "updated", target.path)
                    }
                } catch {
                    NSLog("[Fugue] could not place %@: %@", target.path, error.localizedDescription)
                    return decision
                }
            case .skip(.upToDate):
                break
            case .skip:
                return decision
            }
            // The launcher is there now: from here on, its absence means someone removed it.
            if !seenIn.contains(folder) {
                seenIn.append(folder)
                defaults.set(seenIn, forKey: seenDefaultsKey)
            }
            return decision
        }
    }

    /// Runs `body` holding an exclusive `flock` on the folder itself, so runs in two processes
    /// (or two threads) take turns. Without a lock (the folder cannot be opened) it runs anyway.
    public static func withLock<T>(on folder: URL, _ body: () -> T) -> T {
        let fd = open(folder.path, O_RDONLY)
        guard fd >= 0 else { return body() }
        defer { close(fd) }
        while flock(fd, LOCK_EX) != 0 {
            guard errno == EINTR else { return body() }
        }
        defer { flock(fd, LOCK_UN) }
        return body()
    }

    /// To the Trash, so a user who wants the old launcher back finds it there; deleted when the
    /// Trash cannot take it.
    public static func moveToTrash(_ url: URL) throws {
        let fm = FileManager.default
        do {
            try fm.trashItem(at: url, resultingItemURL: nil)
        } catch {
            try fm.removeItem(at: url)
        }
    }

    /// Copies next to the target first, then swaps it in, so a half-copied launcher never shows.
    public static func copyLauncher(from source: URL, to target: URL) throws {
        let fm = FileManager.default
        let staging = target.deletingLastPathComponent()
            .appendingPathComponent(".\(installedName).\(UUID().uuidString)")
        try fm.copyItem(at: source, to: staging)
        do {
            if fm.fileExists(atPath: target.path) {
                _ = try fm.replaceItemAt(target, withItemAt: staging)
            } else {
                try fm.moveItem(at: staging, to: target)
            }
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
    }
}
