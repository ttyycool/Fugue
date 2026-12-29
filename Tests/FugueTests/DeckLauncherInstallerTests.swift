import XCTest
@testable import Fugue
import FugueTestDefaults

/// Fugue puts the "Fugue Agents.app" launcher it carries beside itself in Applications, so users
/// whom an update (not the DMG) brought Fugue Agents to get its icon too, and replaces the
/// "Fugue Deck.app" launcher an older Fugue put there.
final class DeckLauncherInstallerTests: XCTestCase {
    private var root: URL!
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("deck-launcher-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = TestDefaults.name("deck-launcher-tests-\(UUID().uuidString)")
        defaults = TestDefaults.suite(suite)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        defaults.removePersistentDomain(forName: suite)
    }

    private func writeBundle(_ url: URL, id: String, revision: Int? = nil, marker: String = "") throws {
        try FileManager.default.createDirectory(at: url.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        var plist: [String: Any] = ["CFBundleIdentifier": id]
        if let revision { plist[DeckLauncherInstaller.revisionKey] = revision }
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: url.appendingPathComponent("Contents/Info.plist"))
        try Data(marker.utf8).write(to: url.appendingPathComponent("Contents/MacOS/FugueDeckLauncher"))
    }

    /// A Fugue.app in `folder` with Deck embedded and the launcher bundled.
    private func makeFugue(in folder: String, launcherRevision: Int = 1, deck: Bool = true) throws -> URL {
        let app = root.appendingPathComponent(folder).appendingPathComponent("Fugue.app")
        if deck {
            try writeBundle(app.appendingPathComponent(DeckLauncherInstaller.embeddedDeckPath), id: "dev.fugue.deck")
        }
        try writeBundle(app.appendingPathComponent(DeckLauncherInstaller.bundledLauncherPath),
                        id: "dev.fugue.deck.launcher", revision: launcherRevision, marker: "r\(launcherRevision)")
        return app
    }

    private func installedMarker(_ app: URL, name: String = "Fugue Agents.app") throws -> String {
        let exe = app.deletingLastPathComponent().appendingPathComponent("\(name)/Contents/MacOS/FugueDeckLauncher")
        return try String(contentsOf: exe, encoding: .utf8)
    }

    /// An installer that deletes what it takes away (tests never use the user's Trash) and
    /// remembers it.
    private final class Discarded: @unchecked Sendable {
        private let lock = NSLock()
        private var urls: [URL] = []
        var all: [URL] { lock.lock(); defer { lock.unlock() }; return urls }
        func add(_ url: URL) { lock.lock(); urls.append(url); lock.unlock() }
    }

    private func installer(_ discarded: Discarded, pause: TimeInterval = 0) -> DeckLauncherInstaller {
        var installer = DeckLauncherInstaller()
        installer.discard = { url in
            if pause > 0 { Thread.sleep(forTimeInterval: pause) }
            try FileManager.default.removeItem(at: url)
            discarded.add(url)
        }
        return installer
    }

    func testAddsTheLauncherOnceAndRespectsItsRemoval() throws {
        let app = try makeFugue(in: "Applications")
        let target = app.deletingLastPathComponent().appendingPathComponent("Fugue Agents.app")

        XCTAssertEqual(DeckLauncherInstaller.run(app: app, defaults: defaults), .install)
        XCTAssertEqual(try installedMarker(app), "r1")
        XCTAssertEqual(DeckLauncherInstaller().bundleInfo(target)?.identifier, "dev.fugue.deck.launcher")
        XCTAssertEqual(DeckLauncherInstaller.run(app: app, defaults: defaults), .skip(.upToDate))

        // The user dragged it to the Trash: Fugue does not put it back.
        try FileManager.default.removeItem(at: target)
        XCTAssertEqual(DeckLauncherInstaller.run(app: app, defaults: defaults), .skip(.removedByUser))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        // No staging copies left behind.
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: app.deletingLastPathComponent().path)
        XCTAssertEqual(leftovers, ["Fugue.app"])
    }

    /// Dragged from the DMG first: Fugue only notes it is there, and later removal sticks.
    func testALauncherFromTheDMGCountsAsSeen() throws {
        let app = try makeFugue(in: "Applications")
        let target = app.deletingLastPathComponent().appendingPathComponent("Fugue Agents.app")
        try writeBundle(target, id: "dev.fugue.deck.launcher", revision: 1, marker: "dmg")
        XCTAssertEqual(DeckLauncherInstaller.run(app: app, defaults: defaults), .skip(.upToDate))
        XCTAssertEqual(try installedMarker(app), "dmg")
        try FileManager.default.removeItem(at: target)
        XCTAssertEqual(DeckLauncherInstaller.run(app: app, defaults: defaults), .skip(.removedByUser))
    }

    func testANewerLauncherReplacesTheOldOne() throws {
        let app = try makeFugue(in: "Applications", launcherRevision: 1)
        XCTAssertEqual(DeckLauncherInstaller.run(app: app, defaults: defaults), .install)
        // An update brings launcher revision 2.
        try writeBundle(app.appendingPathComponent(DeckLauncherInstaller.bundledLauncherPath),
                        id: "dev.fugue.deck.launcher", revision: 2, marker: "r2")
        XCTAssertEqual(DeckLauncherInstaller.run(app: app, defaults: defaults), .update)
        XCTAssertEqual(try installedMarker(app), "r2")
    }

    /// Someone else's "Fugue Agents.app" is never touched.
    func testLeavesAForeignFugueAgentsAlone() throws {
        let app = try makeFugue(in: "Applications")
        let target = app.deletingLastPathComponent().appendingPathComponent("Fugue Agents.app")
        try writeBundle(target, id: "com.example.agents", marker: "standalone")
        XCTAssertEqual(DeckLauncherInstaller.run(app: app, defaults: defaults), .skip(.notOurs))
        XCTAssertEqual(try installedMarker(app), "standalone")
        // Once it is gone, the launcher takes its place.
        try FileManager.default.removeItem(at: target)
        XCTAssertEqual(DeckLauncherInstaller.run(app: app, defaults: defaults), .install)
    }

    // MARK: The rename (Fugue Deck → Fugue Agents)

    /// After an update, the "Fugue Deck.app" launcher an older Fugue put here opens a
    /// `Contents/Applications/Fugue Deck.app` that is gone: ours is replaced by "Fugue
    /// Agents.app" and taken away, once.
    func testReplacesOurOldLauncherWithTheRenamedOne() throws {
        let app = try makeFugue(in: "Applications", launcherRevision: 3)
        let folder = app.deletingLastPathComponent()
        let old = folder.appendingPathComponent("Fugue Deck.app")
        try writeBundle(old, id: "dev.fugue.deck.launcher", revision: 2, marker: "old")
        // It was placed by an older Fugue, which noted the folder.
        defaults.set([folder.standardizedFileURL.path], forKey: DeckLauncherInstaller.seenDefaultsKey)
        let discarded = Discarded()

        XCTAssertEqual(DeckLauncherInstaller().decide(app: app, seen: true), .migrate)
        XCTAssertEqual(DeckLauncherInstaller.run(app: app, defaults: defaults, installer: installer(discarded)), .migrate)
        XCTAssertEqual(try installedMarker(app), "r3")
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertEqual(discarded.all.map(\.lastPathComponent), ["Fugue Deck.app"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), ["Fugue Agents.app", "Fugue.app"])
        // Done: the next launch has nothing to do.
        XCTAssertEqual(DeckLauncherInstaller.run(app: app, defaults: defaults, installer: installer(discarded)), .skip(.upToDate))
        XCTAssertEqual(discarded.all.count, 1)
        XCTAssertEqual(defaults.stringArray(forKey: DeckLauncherInstaller.seenDefaultsKey), [folder.standardizedFileURL.path])
    }

    /// An old launcher the seen-flag never heard of (dragged from an old DMG before any Fugue ran)
    /// is replaced too, and the folder is noted from then on.
    func testReplacesAnOldLauncherThatWasNeverNoted() throws {
        let app = try makeFugue(in: "Applications", launcherRevision: 3)
        let folder = app.deletingLastPathComponent()
        try writeBundle(folder.appendingPathComponent("Fugue Deck.app"), id: "dev.fugue.deck.launcher", revision: 1, marker: "dmg")
        let discarded = Discarded()
        XCTAssertEqual(DeckLauncherInstaller.run(app: app, defaults: defaults, installer: installer(discarded)), .migrate)
        XCTAssertEqual(try installedMarker(app), "r3")
        XCTAssertEqual(defaults.stringArray(forKey: DeckLauncherInstaller.seenDefaultsKey), [folder.standardizedFileURL.path])
        // Removed by the user afterwards: not put back, under either name.
        try FileManager.default.removeItem(at: folder.appendingPathComponent("Fugue Agents.app"))
        XCTAssertEqual(DeckLauncherInstaller.run(app: app, defaults: defaults, installer: installer(discarded)), .skip(.removedByUser))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["Fugue.app"])
    }

    /// Both names present, the new one from the DMG: the new one stays as it is, the old one goes.
    func testTheOldLauncherGoesBesideACurrentOne() throws {
        let app = try makeFugue(in: "Applications", launcherRevision: 3)
        let folder = app.deletingLastPathComponent()
        try writeBundle(folder.appendingPathComponent("Fugue Agents.app"), id: "dev.fugue.deck.launcher", revision: 3, marker: "dmg")
        try writeBundle(folder.appendingPathComponent("Fugue Deck.app"), id: "dev.fugue.deck.launcher", revision: 2, marker: "old")
        let discarded = Discarded()
        XCTAssertEqual(DeckLauncherInstaller.run(app: app, defaults: defaults, installer: installer(discarded)), .migrate)
        XCTAssertEqual(try installedMarker(app), "dmg", "an up-to-date launcher is not copied over")
        XCTAssertEqual(discarded.all.map(\.lastPathComponent), ["Fugue Deck.app"])
    }

    /// A "Fugue Deck.app" with another bundle identifier (a standalone Deck) is never touched, seen
    /// or not; the launcher goes beside it when the folder never had one.
    func testLeavesAForeignFugueDeckAlone() throws {
        let app = try makeFugue(in: "Applications")
        let folder = app.deletingLastPathComponent()
        let foreign = folder.appendingPathComponent("Fugue Deck.app")
        try writeBundle(foreign, id: "dev.fugue.deck", marker: "standalone")
        let discarded = Discarded()
        XCTAssertEqual(DeckLauncherInstaller.run(app: app, defaults: defaults, installer: installer(discarded)), .install)
        XCTAssertEqual(try installedMarker(app, name: "Fugue Deck.app"), "standalone")
        XCTAssertEqual(try installedMarker(app), "r1")
        XCTAssertTrue(discarded.all.isEmpty)

        // The user removed ours; theirs is still left alone.
        try FileManager.default.removeItem(at: folder.appendingPathComponent("Fugue Agents.app"))
        XCTAssertEqual(DeckLauncherInstaller.run(app: app, defaults: defaults, installer: installer(discarded)), .skip(.removedByUser))
        XCTAssertEqual(try installedMarker(app, name: "Fugue Deck.app"), "standalone")
        XCTAssertTrue(discarded.all.isEmpty)

        // Without an identifier it is not ours either.
        let bare = try makeFugue(in: "Bare/Applications")
        let unnamed = bare.deletingLastPathComponent().appendingPathComponent("Fugue Deck.app")
        try FileManager.default.createDirectory(at: unnamed.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        XCTAssertEqual(DeckLauncherInstaller().decide(app: bare, seen: false), .install)
        XCTAssertEqual(DeckLauncherInstaller().decide(app: bare, seen: true), .skip(.removedByUser))
    }

    /// Our old launcher behind someone else's "Fugue Agents.app": nothing is touched.
    func testNothingMovesWhenTheNewNameIsTaken() throws {
        let app = try makeFugue(in: "Applications")
        let folder = app.deletingLastPathComponent()
        try writeBundle(folder.appendingPathComponent("Fugue Agents.app"), id: "com.example.agents", marker: "theirs")
        try writeBundle(folder.appendingPathComponent("Fugue Deck.app"), id: "dev.fugue.deck.launcher", revision: 1, marker: "old")
        let discarded = Discarded()
        XCTAssertEqual(DeckLauncherInstaller.run(app: app, defaults: defaults, installer: installer(discarded)), .skip(.notOurs))
        XCTAssertEqual(try installedMarker(app), "theirs")
        XCTAssertEqual(try installedMarker(app, name: "Fugue Deck.app"), "old")
        XCTAssertTrue(discarded.all.isEmpty)
    }

    /// The Terminal app, the menu bar helper and Fugue Agents may all start at once after an
    /// update: the runs take turns (a lock on the folder), so one of them does the work and the
    /// others find it done. The discard waits a little, so the runs really overlap.
    func testConcurrentRunsDoTheWorkOnce() throws {
        let app = try makeFugue(in: "Applications", launcherRevision: 3)
        let folder = app.deletingLastPathComponent()
        try writeBundle(folder.appendingPathComponent("Fugue Deck.app"), id: "dev.fugue.deck.launcher", revision: 2, marker: "old")
        let discarded = Discarded()
        let lock = NSLock()
        var decisions: [DeckLauncherInstaller.Decision] = []
        let suite = suite!
        DispatchQueue.concurrentPerform(iterations: 6) { _ in
            // Each run with its own UserDefaults object, as separate processes have.
            let own = TestDefaults.suite(suite)!
            let decision = DeckLauncherInstaller.run(app: app, defaults: own, installer: installer(discarded, pause: 0.2))
            lock.lock(); decisions.append(decision); lock.unlock()
        }
        XCTAssertEqual(decisions.filter { $0 == .migrate }.count, 1, "\(decisions)")
        XCTAssertEqual(decisions.filter { $0 == .skip(.upToDate) }.count, 5, "\(decisions)")
        XCTAssertEqual(discarded.all.count, 1)
        XCTAssertEqual(try installedMarker(app), "r3")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), ["Fugue Agents.app", "Fugue.app"],
                       "no staging copy left behind")
    }

    /// The lock is a real `flock` on the folder: another process (a Python child here) that takes
    /// it waits until the run lets go.
    func testTheLockIsTakenAcrossProcesses() throws {
        let folder = root.appendingPathComponent("Applications")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let python = "/usr/bin/python3"
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: python), "no /usr/bin/python3")
        let child = Process()
        child.executableURL = URL(fileURLWithPath: python)
        child.arguments = ["-I", "-c", "import fcntl,os,sys,time;fd=os.open(sys.argv[1],os.O_RDONLY);t=time.time();fcntl.flock(fd,fcntl.LOCK_EX);print('%.2f'%(time.time()-t))", folder.path]
        let out = Pipe()
        child.standardOutput = out
        DeckLauncherInstaller.withLock(on: folder) {
            try? child.run()
            Thread.sleep(forTimeInterval: 1.0)
        }
        child.waitUntilExit()
        let waited = Double(String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)) ?? -1
        XCTAssertGreaterThan(waited, 0.5, "the child took the lock while the run held it")
    }

    /// An install built before the rename (only the old names inside Fugue.app) still gets its
    /// launcher, under the new name.
    func testAnInstallWithTheOldNamesInsideStillWorks() throws {
        let app = root.appendingPathComponent("Old/Applications/Fugue.app")
        try writeBundle(app.appendingPathComponent("Contents/Applications/Fugue Deck.app"), id: "dev.fugue.deck")
        try writeBundle(app.appendingPathComponent(DeckLauncherInstaller.legacyBundledLauncherPath),
                        id: "dev.fugue.deck.launcher", revision: 2, marker: "legacy")
        XCTAssertEqual(DeckLauncherInstaller.run(app: app, defaults: defaults), .install)
        XCTAssertEqual(try installedMarker(app), "legacy")
    }

    func testOnlyActsForAFugueInAnApplicationsFolderThatCarriesDeck() throws {
        let dist = try makeFugue(in: "dist")
        XCTAssertEqual(DeckLauncherInstaller.run(app: dist, defaults: defaults), .skip(.notInApplications))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("dist/Fugue Agents.app").path))

        let noDeck = try makeFugue(in: "Older/Applications", deck: false)
        XCTAssertEqual(DeckLauncherInstaller.run(app: noDeck, defaults: defaults), .skip(.noEmbeddedDeck))

        let translocated = URL(fileURLWithPath: "/private/var/folders/x/AppTranslocation/ABC/d/Applications/Fugue.app")
        XCTAssertEqual(DeckLauncherInstaller().decide(app: translocated, seen: false), .skip(.translocated))
    }

    /// The launcher must never take a Dock tile of its own next to the app it opens: it is an
    /// agent app (LSUIElement), not background-only, so its error alert can still come forward.
    /// Its revision moved past 1 so installed launchers from before that change are replaced, and
    /// past 2 with the rename to Fugue Agents.
    func testTheLauncherBundleStaysOutOfTheDock() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: repo.appendingPathComponent("Resources/FugueDeckLauncher/Info.plist"))
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertEqual(plist["LSUIElement"] as? Bool, true)
        XCTAssertNil(plist["LSBackgroundOnly"])
        XCTAssertGreaterThanOrEqual((plist[DeckLauncherInstaller.revisionKey] as? NSNumber)?.intValue ?? 0, 3)
        XCTAssertEqual(plist["CFBundleDisplayName"] as? String, "Fugue Agents")
        XCTAssertEqual(plist["CFBundleName"] as? String, "Fugue Agents")
        let deckData = try Data(contentsOf: repo.appendingPathComponent("Resources/FugueDeck/Info.plist"))
        let deckPlist = try XCTUnwrap(PropertyListSerialization.propertyList(from: deckData, format: nil) as? [String: Any])
        XCTAssertEqual(deckPlist["CFBundleDisplayName"] as? String, "Fugue Agents")
        XCTAssertEqual(deckPlist["CFBundleName"] as? String, "Fugue Agents")
        XCTAssertEqual(deckPlist["CFBundleIdentifier"] as? String, "dev.fugue.deck", "the identifier keeps its settings")

        // On the way to Fugue Agents it opens nothing of its own: NSApplication only for the error alert.
        let source = try String(contentsOf: repo.appendingPathComponent("Sources/FugueDeckLauncher/main.swift"), encoding: .utf8)
        let code = source.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        XCTAssertEqual(code.filter { $0.contains("NSApplication.shared") }.count, 1)
        XCTAssertFalse(code.contains { $0.contains(".run()") })
        XCTAssertTrue(code.contains { $0.contains("dispatchMain()") })
    }
}
