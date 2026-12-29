import Darwin
import FugueTestDefaults
import XCTest
@testable import FugueServerSettingsKit

/// Moving a copy opened from the disk image into Applications: where a copy counts as "not
/// installed", what is done about an install already there, and the copy itself. Everything is
/// decided from injected values and copied between scratch folders; the real Applications
/// folders and preferences are never touched, and no alert is shown.
final class ApplicationsInstallTests: XCTestCase {
    private var root: URL!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("apps-install-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defaults = TestDefaults.make("apps-install")
    }

    override func tearDownWithError() throws {
        // Folders a test made read-only must be writable again to be removed.
        if let all = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) {
            for case let url as URL in all where url.hasDirectoryPath { chmod(url.path, 0o755) }
        }
        try? FileManager.default.removeItem(at: root)
        ServerSettingsLocalization.language = .english
    }

    // MARK: Fixtures

    private func writeInfo(_ info: [String: Any], to bundle: URL) throws {
        let contents = bundle.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
    }

    /// A Fugue.app in `folder` (under the scratch root) with Deck, the launcher and the helper.
    @discardableResult
    private func makeFugue(in folder: String, build: String, identifier: String = "test.fugue.terminal", marker: String = "") throws -> URL {
        let app = root.appendingPathComponent(folder).appendingPathComponent("Fugue.app", isDirectory: true)
        try writeInfo(["CFBundleIdentifier": identifier, "CFBundleVersion": build, "CFBundleExecutable": "Fugue"], to: app)
        try Data("#!/bin/sh\necho fugue \(build) \(marker)\n".utf8).write(to: app.appendingPathComponent("Contents/MacOS/Fugue"))
        chmod(app.appendingPathComponent("Contents/MacOS/Fugue").path, 0o755)
        try writeInfo(["CFBundleIdentifier": identifier + ".deck", "CFBundleVersion": build],
                      to: app.appendingPathComponent(DeckLauncherInstaller.embeddedDeckPath))
        let launcher = app.appendingPathComponent(DeckLauncherInstaller.bundledLauncherPath)
        try writeInfo(["CFBundleIdentifier": identifier + ".deck.launcher", DeckLauncherInstaller.revisionKey: 2], to: launcher)
        try Data("launcher \(build)".utf8).write(to: launcher.appendingPathComponent("Contents/MacOS/FugueDeckLauncher"))
        try writeInfo(["CFBundleIdentifier": identifier + ".server", "CFBundleVersion": build],
                      to: app.appendingPathComponent(FugueInstall.helperRelativePath))
        return app
    }

    private func folder(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func attribute(_ name: String, of url: URL) -> String? {
        var buffer = [UInt8](repeating: 0, count: 256)
        let size = getxattr(url.path, name, &buffer, buffer.count, 0, XATTR_NOFOLLOW)
        return size < 0 ? nil : String(decoding: buffer[0..<size], as: UTF8.self)
    }

    private func setAttribute(_ name: String, _ value: String, on url: URL) {
        let bytes = Array(value.utf8)
        XCTAssertEqual(setxattr(url.path, name, bytes, bytes.count, 0, XATTR_NOFOLLOW), 0, "setxattr \(name) on \(url.lastPathComponent)")
    }

    private func read(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }

    /// An installer that sees the scratch folders as they are and no running Terminal app.
    private func installer(terminalRunningAt running: URL? = nil) -> ApplicationsInstall {
        var installer = ApplicationsInstall()
        installer.terminalAppRunning = { $0.standardizedFileURL == running?.standardizedFileURL }
        return installer
    }

    // MARK: Where a copy runs from

    func testOnlyAReadOnlyVolumeOrATranslocatedCopyIsNotAnInstall() {
        let readOnly = UInt32(MNT_RDONLY)
        let ordinary = UInt32(MNT_LOCAL | MNT_JOURNALED | MNT_NOSUID)
        // The mounted disk image.
        XCTAssertEqual(InstallLocation.problem(bundlePath: "/Volumes/Fugue/Fugue.app", volumeFlags: readOnly | UInt32(MNT_LOCAL)), .readOnlyVolume)
        XCTAssertEqual(InstallLocation.problem(bundlePath: "/Volumes/Fugue/Fugue.app/Contents/Applications/Fugue Agents.app", volumeFlags: readOnly),
                       .readOnlyVolume)
        // App Translocation, whatever the flags say (its mirror is read-only too).
        let translocated = "/private/var/folders/ab/xyz/T/AppTranslocation/6B2F0E5C-0000-4000-8000-000000000000/d/Fugue.app"
        XCTAssertEqual(InstallLocation.problem(bundlePath: translocated, volumeFlags: readOnly), .translocated)
        XCTAssertEqual(InstallLocation.problem(bundlePath: translocated, volumeFlags: ordinary), .translocated)
        // A copy anywhere on a writable volume is left alone.
        for path in ["/Applications/Fugue.app", "/Users/someone/Applications/Fugue.app", "/Users/someone/Downloads/Fugue.app",
                     "/Users/someone/repos/Fugue/dist/Fugue.app", "/Users/someone/repos/Fugue/dist/Fugue Dev.app",
                     "/Volumes/External/Apps/Fugue.app"] {
            XCTAssertNil(InstallLocation.problem(bundlePath: path, volumeFlags: ordinary), path)
            XCTAssertNil(InstallLocation.problem(bundlePath: path, volumeFlags: 0), path)
        }
    }

    /// The flags are read from the real volume: this scratch folder's is writable, the sealed
    /// system volume is not, and a path that is not there claims nothing.
    func testVolumeFlagsComeFromTheVolumeTheBundleIsOn() throws {
        let app = try makeFugue(in: "dist", build: "10")
        XCTAssertEqual(InstallLocation.volumeFlags(at: app.path) & UInt32(MNT_RDONLY), 0)
        XCTAssertNil(InstallLocation.problem(of: app))
        XCTAssertEqual(InstallLocation.volumeFlags(at: root.appendingPathComponent("nothing-here").path), 0)
        let system = "/System/Applications/Calculator.app"
        try XCTSkipUnless(FileManager.default.fileExists(atPath: system), "no \(system)")
        XCTAssertNotEqual(InstallLocation.volumeFlags(at: system) & UInt32(MNT_RDONLY), 0, "the system volume is mounted read-only")
        XCTAssertEqual(InstallLocation.problem(of: URL(fileURLWithPath: system)), .readOnlyVolume)
    }

    func testThePromptIsSkippedUnderXCTestAndForBuildsThatRunFromTheBuildDirectory() {
        XCTAssertTrue(ApplicationsInstallPrompt.applies(isDebugBuild: false, bundleIdentifier: "local.fugue.terminal", underXCTest: false))
        XCTAssertTrue(ApplicationsInstallPrompt.applies(isDebugBuild: false, bundleIdentifier: "dev.fugue.deck", underXCTest: false),
                      "the release Deck's identifier starts with dev, and is not a dev build")
        XCTAssertTrue(ApplicationsInstallPrompt.applies(isDebugBuild: false, bundleIdentifier: "local.fugue.qa", underXCTest: false))
        XCTAssertTrue(ApplicationsInstallPrompt.applies(isDebugBuild: false, bundleIdentifier: nil, underXCTest: false))
        XCTAssertFalse(ApplicationsInstallPrompt.applies(isDebugBuild: false, bundleIdentifier: "local.fugue.terminal", underXCTest: true))
        XCTAssertFalse(ApplicationsInstallPrompt.applies(isDebugBuild: true, bundleIdentifier: "local.fugue.terminal", underXCTest: false))
        for flavour in ["local.fugue.debug", "local.fugue.dev", "local.fugue.dev.deck", "local.fugue.debug.deck", "local.fugue.dev.deck.launcher"] {
            XCTAssertFalse(ApplicationsInstallPrompt.applies(isDebugBuild: false, bundleIdentifier: flavour, underXCTest: false), flavour)
        }
        XCTAssertFalse(InstallLocation.runsFromBuildDirectory(bundleIdentifier: "local.fugue.developer"))
    }

    /// Asking Security where a bundle really is must be safe for one that is not translocated:
    /// the lookup is there on this macOS and answers with nothing or the same place.
    func testTheOriginalPlaceOfABundleThatIsNotTranslocated() throws {
        let app = try makeFugue(in: "dist", build: "10")
        XCTAssertNotNil(dlsym(dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY), "SecTranslocateCreateOriginalPathForURL"),
                        "the lookup is in Security on this macOS")
        if let original = InstallLocation.originalURL(ofTranslocated: app) {
            XCTAssertEqual(original.resolvingSymlinksInPath().path, app.resolvingSymlinksInPath().path)
        }
    }

    func testTheAppToInstallIsTheFugueAroundTheProgramAlsoForADeckTranslocatedAlone() throws {
        let app = try makeFugue(in: "image", build: "10")
        let deck = app.appendingPathComponent(DeckLauncherInstaller.embeddedDeckPath)
        XCTAssertEqual(ApplicationsInstall.source(for: app, original: { _ in XCTFail("not asked"); return nil })?.path, app.path)
        XCTAssertEqual(ApplicationsInstall.source(for: deck, original: { _ in XCTFail("not asked"); return nil })?.path, app.path)
        // macOS mirrored the embedded Deck alone: nothing around it there.
        let alone = URL(fileURLWithPath: "/private/var/folders/ab/T/AppTranslocation/1234/d/Fugue Agents.app")
        XCTAssertEqual(ApplicationsInstall.source(for: alone, original: { _ in deck })?.path, app.path)
        XCTAssertNil(ApplicationsInstall.source(for: alone, original: { _ in nil }))
        // A Deck outside any Fugue.app has nothing to install.
        let stray = try folder("stray").appendingPathComponent("Fugue Agents.app")
        try writeInfo(["CFBundleIdentifier": "dev.fugue.deck"], to: stray)
        XCTAssertNil(ApplicationsInstall.source(for: stray, original: { _ in XCTFail("not asked"); return nil }))
        XCTAssertEqual(ApplicationsInstall.programURL(.terminal, in: app).path, app.path)
        XCTAssertEqual(ApplicationsInstall.programURL(.deck, in: app).path, deck.path)
    }

    // MARK: The plan

    func testThePlanGoesToTheFirstFolderThatCanBeWritten() throws {
        let source = try makeFugue(in: "image", build: "10")
        let system = try folder("system/Applications")
        let home = root.appendingPathComponent("home/Applications")       // not there yet
        try FileManager.default.createDirectory(at: home.deletingLastPathComponent(), withIntermediateDirectories: true)
        XCTAssertEqual(installer().plan(source: source, folders: [system, home]),
                       .install(destination: system.appendingPathComponent("Fugue.app", isDirectory: true), replacing: nil))
        // /Applications cannot be written (a standard user): the user's own, made when needed.
        chmod(system.path, 0o555)
        XCTAssertEqual(installer().plan(source: source, folders: [system, home]),
                       .install(destination: home.appendingPathComponent("Fugue.app", isDirectory: true), replacing: nil))
        chmod(home.deletingLastPathComponent().path, 0o555)
        XCTAssertEqual(installer().plan(source: source, folders: [system, home]), .blocked(.noWritableFolder))
        XCTAssertEqual(installer().plan(source: source, folders: []), .blocked(.noWritableFolder))
    }

    func testAnInstallAlreadyThereIsReplacedOnlyWhenItIsTheSameAppNotNewerAndNotRunning() throws {
        let source = try makeFugue(in: "image", build: "100")
        let applications = try folder("Applications")
        let destination = applications.appendingPathComponent("Fugue.app", isDirectory: true)
        func plan(running: Bool = false) -> ApplicationsInstall.Plan {
            installer(terminalRunningAt: running ? destination : nil).plan(source: source, folders: [applications])
        }
        func existing(build: String, identifier: String = "test.fugue.terminal") throws {
            try? FileManager.default.removeItem(at: destination)
            try makeFugue(in: "Applications", build: build, identifier: identifier)
        }
        try existing(build: "99")
        XCTAssertEqual(plan(), .install(destination: destination, replacing: .init(identifier: "test.fugue.terminal", build: "99")))
        try existing(build: "100")
        XCTAssertEqual(plan(), .install(destination: destination, replacing: .init(identifier: "test.fugue.terminal", build: "100")),
                       "an equal build is replaced")
        try existing(build: "101")
        XCTAssertEqual(plan(), .openExisting(destination, reason: .newerBuild))
        // Its Terminal app runs: never replaced under it, older or not.
        try existing(build: "99")
        XCTAssertEqual(plan(running: true), .openExisting(destination, reason: .terminalAppRunning))
        try existing(build: "101")
        XCTAssertEqual(plan(running: true), .openExisting(destination, reason: .terminalAppRunning))
        // Another app with the name, or something that is no app at all, is never written over.
        try existing(build: "1", identifier: "com.example.other")
        XCTAssertEqual(plan(), .blocked(.otherAppInTheWay(destination)))
        try FileManager.default.removeItem(at: destination)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        XCTAssertEqual(plan(), .blocked(.otherAppInTheWay(destination)))
    }

    /// An install in the user's own Applications is the one that is updated or opened, even
    /// when /Applications could take a copy; one that cannot be replaced where it is (a standard
    /// user and an install in /Applications) leaves the user's own folder.
    func testAnInstallInEitherFolderDecidesBeforeTheFirstWritableFolder() throws {
        let source = try makeFugue(in: "image", build: "100")
        let system = try folder("system/Applications")
        let home = try folder("home/Applications")
        let inHome = try makeFugue(in: "home/Applications", build: "99")
        XCTAssertEqual(installer().plan(source: source, folders: [system, home]),
                       .install(destination: inHome, replacing: .init(identifier: "test.fugue.terminal", build: "99")))
        XCTAssertEqual(installer(terminalRunningAt: inHome).plan(source: source, folders: [system, home]),
                       .openExisting(inHome, reason: .terminalAppRunning))

        try FileManager.default.removeItem(at: inHome)
        let inSystem = try makeFugue(in: "system/Applications", build: "99")
        chmod(system.path, 0o555)
        XCTAssertEqual(installer().plan(source: source, folders: [system, home]),
                       .install(destination: home.appendingPathComponent("Fugue.app", isDirectory: true), replacing: nil))
        // Running or newer, it is opened: that needs no write.
        XCTAssertEqual(installer(terminalRunningAt: inSystem).plan(source: source, folders: [system, home]),
                       .openExisting(inSystem, reason: .terminalAppRunning))
        chmod(system.path, 0o755)
        try FileManager.default.removeItem(at: inSystem)
        try makeFugue(in: "system/Applications", build: "101")
        chmod(system.path, 0o555)
        XCTAssertEqual(installer().plan(source: source, folders: [system, home]), .openExisting(inSystem, reason: .newerBuild))
    }

    func testBuildsCompareAsNumbers() {
        XCTAssertTrue(ApplicationsInstall.isNewer("1000", than: "999"))
        XCTAssertFalse(ApplicationsInstall.isNewer("999", than: "1000"))
        XCTAssertFalse(ApplicationsInstall.isNewer("100", than: "100"))
        XCTAssertTrue(ApplicationsInstall.isNewer("1.2.10", than: "1.2.9"))
        XCTAssertFalse(ApplicationsInstall.isNewer(nil, than: "1"))
        XCTAssertFalse(ApplicationsInstall.isNewer("", than: nil))
        XCTAssertTrue(ApplicationsInstall.isNewer("1", than: nil))
    }

    // MARK: The copy

    func testTheCopyKeepsLinksAttributesAndModesAndDropsOnlyTheQuarantine() throws {
        let source = try makeFugue(in: "image", build: "10")
        let fm = FileManager.default
        let framework = source.appendingPathComponent("Contents/Frameworks/Thing.framework")
        try fm.createDirectory(at: framework.appendingPathComponent("Versions/A"), withIntermediateDirectories: true)
        try Data("binary".utf8).write(to: framework.appendingPathComponent("Versions/A/Thing"))
        try fm.createSymbolicLink(atPath: framework.appendingPathComponent("Versions/Current").path, withDestinationPath: "A")
        try fm.createSymbolicLink(atPath: framework.appendingPathComponent("Thing").path, withDestinationPath: "Versions/Current/Thing")
        let executable = source.appendingPathComponent("Contents/MacOS/Fugue")
        setAttribute("com.fugue.test.signature", "kept", on: executable)
        let quarantine = "0083;65000000;Safari;"
        for url in [source, executable, framework.appendingPathComponent("Versions/A/Thing"),
                    source.appendingPathComponent(DeckLauncherInstaller.embeddedDeckPath)] {
            setAttribute(ApplicationsInstall.quarantineAttribute, quarantine, on: url)
        }

        let applications = try folder("Applications")
        let destination = applications.appendingPathComponent("Fugue.app", isDirectory: true)
        try ApplicationsInstall.copyApp(from: source, to: destination)

        let copied = destination.appendingPathComponent("Contents/Frameworks/Thing.framework")
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: copied.appendingPathComponent("Versions/Current").path), "A")
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: copied.appendingPathComponent("Thing").path), "Versions/Current/Thing")
        XCTAssertEqual(read(copied.appendingPathComponent("Thing")), "binary")
        let copiedExecutable = destination.appendingPathComponent("Contents/MacOS/Fugue")
        XCTAssertEqual(attribute("com.fugue.test.signature", of: copiedExecutable), "kept")
        XCTAssertTrue(fm.isExecutableFile(atPath: copiedExecutable.path))
        XCTAssertEqual(try fm.attributesOfItem(atPath: copiedExecutable.path)[.posixPermissions] as? Int, 0o755)
        for url in [destination, copiedExecutable, copied.appendingPathComponent("Versions/A/Thing"),
                    destination.appendingPathComponent(DeckLauncherInstaller.embeddedDeckPath)] {
            XCTAssertNil(attribute(ApplicationsInstall.quarantineAttribute, of: url), url.path)
        }
        // The copy on the image is as it was.
        XCTAssertEqual(attribute(ApplicationsInstall.quarantineAttribute, of: source), quarantine)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: applications.path), ["Fugue.app"], "nothing half-copied is left beside it")
    }

    func testReplacingAnInstallLeavesNothingOfTheOldOne() throws {
        let source = try makeFugue(in: "image", build: "11", marker: "new")
        let old = try makeFugue(in: "Applications", build: "10", marker: "old")
        let leftover = old.appendingPathComponent("Contents/Resources/removed-in-11.txt")
        try FileManager.default.createDirectory(at: leftover.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("old".utf8).write(to: leftover)

        try ApplicationsInstall.copyApp(from: source, to: old)
        XCTAssertEqual(read(old.appendingPathComponent("Contents/MacOS/Fugue")), "#!/bin/sh\necho fugue 11 new\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: leftover.path))
        XCTAssertEqual(FugueInstall.buildOnDisk(of: old), "11")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: old.deletingLastPathComponent().path), ["Fugue.app"])
    }

    func testACopyThatFailsLeavesTheInstallAndTheFolderAsTheyWere() throws {
        let old = try makeFugue(in: "Applications", build: "10", marker: "old")
        let missing = root.appendingPathComponent("image/Fugue.app")
        XCTAssertThrowsError(try ApplicationsInstall.copyApp(from: missing, to: old))
        XCTAssertEqual(FugueInstall.buildOnDisk(of: old), "10")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: old.deletingLastPathComponent().path), ["Fugue.app"])
    }

    /// The code signature survives the copy: an ad-hoc signed bundle with a signed script in it,
    /// whose signature lives in extended attributes, and a symbolic link under its seal.
    func testACodeSignedBundleStillVerifiesAfterTheCopy() throws {
        let codesign = "/usr/bin/codesign"
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: codesign), "no codesign")
        func run(_ arguments: [String]) throws -> (status: Int32, output: String) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: codesign)
            process.arguments = arguments
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self))
        }
        let source = try folder("image").appendingPathComponent("Signed.app")
        try writeInfo(["CFBundleIdentifier": "test.fugue.signed", "CFBundleVersion": "1", "CFBundleExecutable": "Signed",
                       "CFBundlePackageType": "APPL"], to: source)
        let executable = source.appendingPathComponent("Contents/MacOS/Signed")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: executable)
        chmod(executable.path, 0o755)
        let resources = source.appendingPathComponent("Contents/Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try Data("resource".utf8).write(to: resources.appendingPathComponent("data.txt"))
        try FileManager.default.createSymbolicLink(atPath: resources.appendingPathComponent("link.txt").path, withDestinationPath: "data.txt")
        let tool = resources.appendingPathComponent("tool.sh")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: tool)
        chmod(tool.path, 0o755)
        let toolSigned = try run(["--force", "--sign", "-", tool.path])
        try XCTSkipUnless(toolSigned.status == 0, "could not sign a scratch script: \(toolSigned.output)")
        let signed = try run(["--force", "--sign", "-", source.path])
        try XCTSkipUnless(signed.status == 0, "could not sign the scratch bundle: \(signed.output)")
        XCTAssertEqual(try run(["--verify", "--deep", "--strict", source.path]).status, 0)
        XCTAssertNotNil(attribute("com.apple.cs.CodeDirectory", of: tool), "a script's signature is in its attributes")
        setAttribute(ApplicationsInstall.quarantineAttribute, "0083;65000000;Safari;", on: source)
        setAttribute(ApplicationsInstall.quarantineAttribute, "0083;65000000;Safari;", on: executable)

        let destination = try folder("Applications").appendingPathComponent("Signed.app")
        try ApplicationsInstall.copyApp(from: source, to: destination)
        let verified = try run(["--verify", "--deep", "--strict", destination.path])
        XCTAssertEqual(verified.status, 0, verified.output)
        let copiedTool = destination.appendingPathComponent("Contents/Resources/tool.sh")
        XCTAssertNotNil(attribute("com.apple.cs.CodeDirectory", of: copiedTool))
        XCTAssertEqual(try run(["--verify", "--strict", copiedTool.path]).status, 0, "the script's own signature came along")
        XCTAssertNil(attribute(ApplicationsInstall.quarantineAttribute, of: destination.appendingPathComponent("Contents/MacOS/Signed")))

        // The check does notice a copy that lost something.
        try Data("changed".utf8).write(to: destination.appendingPathComponent("Contents/Resources/data.txt"))
        XCTAssertNotEqual(try run(["--verify", "--deep", "--strict", destination.path]).status, 0)
    }

    // MARK: Carrying a plan out

    func testInstallingCopiesTheAppPutsTheLauncherBesideItAndNamesWhatToOpen() throws {
        let source = try makeFugue(in: "image", build: "10")
        let applications = try folder("Applications")
        let destination = applications.appendingPathComponent("Fugue.app", isDirectory: true)
        let plan = installer().plan(source: source, folders: [applications])
        XCTAssertEqual(plan, .install(destination: destination, replacing: nil))

        let open = try ApplicationsInstall.carryOut(plan, source: source, program: .deck, launcherDefaults: { _ in self.defaults })
        XCTAssertEqual(open?.path, destination.appendingPathComponent(DeckLauncherInstaller.embeddedDeckPath).path,
                       "Deck was opened: the installed copy's Deck is opened")
        XCTAssertEqual(FugueInstall.buildOnDisk(of: destination), "10")
        let launcher = applications.appendingPathComponent("Fugue Agents.app")
        XCTAssertEqual(read(launcher.appendingPathComponent("Contents/MacOS/FugueDeckLauncher")), "launcher 10")
        XCTAssertEqual(defaults.stringArray(forKey: DeckLauncherInstaller.seenDefaultsKey), [applications.standardizedFileURL.path])
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path), "the image's copy stays")

        // The Terminal opened from the image opens the installed Terminal.
        let again = try ApplicationsInstall.carryOut(installer().plan(source: source, folders: [applications]), source: source,
                                                     program: .terminal, launcherDefaults: { _ in self.defaults })
        XCTAssertEqual(again?.path, destination.path)
    }

    func testTheLauncherRulesHoldForAnInstalledCopy() throws {
        let source = try makeFugue(in: "image", build: "10")
        // A launcher the user removed from this folder is not put back.
        let applications = try folder("Applications")
        defaults.set([applications.standardizedFileURL.path], forKey: DeckLauncherInstaller.seenDefaultsKey)
        try ApplicationsInstall.carryOut(.install(destination: applications.appendingPathComponent("Fugue.app", isDirectory: true), replacing: nil),
                                         source: source, program: .terminal, launcherDefaults: { _ in self.defaults })
        XCTAssertFalse(FileManager.default.fileExists(atPath: applications.appendingPathComponent("Fugue Agents.app").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: applications.appendingPathComponent("Fugue Deck.app").path))

        // Someone else's "Fugue Agents.app" is never written over.
        let other = try folder("other/Applications")
        let foreign = other.appendingPathComponent("Fugue Agents.app")
        try writeInfo(["CFBundleIdentifier": "com.example.agents"], to: foreign)
        try Data("theirs".utf8).write(to: foreign.appendingPathComponent("Contents/MacOS/FugueDeckLauncher"))
        try ApplicationsInstall.carryOut(.install(destination: other.appendingPathComponent("Fugue.app", isDirectory: true), replacing: nil),
                                         source: source, program: .terminal, launcherDefaults: { _ in TestDefaults.make("apps-install-other") })
        XCTAssertEqual(read(foreign.appendingPathComponent("Contents/MacOS/FugueDeckLauncher")), "theirs")

        // Nor someone else's "Fugue Deck.app" (the old launcher name): ours goes beside it.
        let third = try folder("third/Applications")
        let foreignOld = third.appendingPathComponent("Fugue Deck.app")
        try writeInfo(["CFBundleIdentifier": "com.example.deck"], to: foreignOld)
        try Data("theirs".utf8).write(to: foreignOld.appendingPathComponent("Contents/MacOS/FugueDeckLauncher"))
        try ApplicationsInstall.carryOut(.install(destination: third.appendingPathComponent("Fugue.app", isDirectory: true), replacing: nil),
                                         source: source, program: .terminal, launcherDefaults: { _ in TestDefaults.make("apps-install-third") })
        XCTAssertEqual(read(foreignOld.appendingPathComponent("Contents/MacOS/FugueDeckLauncher")), "theirs")
        XCTAssertEqual(read(third.appendingPathComponent("Fugue Agents.app/Contents/MacOS/FugueDeckLauncher")), "launcher 10")

        // Only a folder named Applications gets one.
        let elsewhere = try folder("Tools")
        try ApplicationsInstall.carryOut(.install(destination: elsewhere.appendingPathComponent("Fugue.app", isDirectory: true), replacing: nil),
                                         source: source, program: .terminal, launcherDefaults: { _ in TestDefaults.make("apps-install-tools") })
        XCTAssertTrue(FileManager.default.fileExists(atPath: elsewhere.appendingPathComponent("Fugue.app", isDirectory: true).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: elsewhere.appendingPathComponent("Fugue Agents.app").path))
    }

    func testAnInstallThatStaysIsOpenedAndNothingIsCopied() throws {
        let source = try makeFugue(in: "image", build: "10", marker: "image")
        let applications = try folder("Applications")
        let existing = try makeFugue(in: "Applications", build: "9", marker: "installed")
        let plan = installer(terminalRunningAt: existing).plan(source: source, folders: [applications])
        XCTAssertEqual(plan, .openExisting(existing, reason: .terminalAppRunning))
        let open = try ApplicationsInstall.carryOut(plan, source: source, program: .deck,
                                                    launcherDefaults: { _ in XCTFail("no launcher is placed"); return self.defaults })
        XCTAssertEqual(open?.path, existing.appendingPathComponent(DeckLauncherInstaller.embeddedDeckPath).path)
        XCTAssertEqual(read(existing.appendingPathComponent("Contents/MacOS/Fugue")), "#!/bin/sh\necho fugue 9 installed\n")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: applications.path), ["Fugue.app"])

        XCTAssertNil(try ApplicationsInstall.carryOut(.blocked(.noWritableFolder), source: source, program: .terminal,
                                                      launcherDefaults: { _ in XCTFail("no launcher is placed"); return self.defaults }))
    }

    func testTheLauncherIsRememberedInTheTerminalAppsPreferencesWhicheverProgramInstalls() throws {
        let app = try makeFugue(in: "Applications", build: "10")
        XCTAssertNil(DeckLauncherInstaller.sharedDefaultsDomain(forInstall: app, ownIdentifier: "test.fugue.terminal"),
                     "the Terminal app uses its own preferences")
        XCTAssertEqual(DeckLauncherInstaller.sharedDefaultsDomain(forInstall: app, ownIdentifier: "test.fugue.terminal.deck"), "test.fugue.terminal")
        XCTAssertNil(DeckLauncherInstaller.sharedDefaultsDomain(forInstall: root.appendingPathComponent("nothing.app"), ownIdentifier: "x"))
    }

    /// Against a real read-only disk image. Mount one that holds a Fugue.app (with its embedded
    /// Deck and bundled launcher) out of Finder's sight and name the app:
    ///
    ///     hdiutil create -srcfolder <folder with Fugue.app> -format UDRO -fs HFS+ image.dmg
    ///     hdiutil attach image.dmg -readonly -nobrowse -mountpoint <scratch mount point>
    ///     INSTALL_TEST_IMAGE_APP=<mount point>/Fugue.app swift test --filter ApplicationsInstallTests
    ///
    /// The image's copy is seen as not installed, and installs into a scratch Applications folder.
    func testAFugueOnAMountedReadOnlyImageIsNotAnInstallAndInstallsFromThere() throws {
        guard let path = ProcessInfo.processInfo.environment["INSTALL_TEST_IMAGE_APP"], !path.isEmpty else {
            throw XCTSkip("INSTALL_TEST_IMAGE_APP not set")
        }
        let app = URL(fileURLWithPath: path, isDirectory: true)
        let deck = app.appendingPathComponent(DeckLauncherInstaller.embeddedDeckPath)
        XCTAssertEqual(InstallLocation.problem(of: app), .readOnlyVolume)
        XCTAssertEqual(InstallLocation.problem(of: deck), .readOnlyVolume)
        XCTAssertEqual(ApplicationsInstall.source(for: deck)?.resolvingSymlinksInPath().path, app.resolvingSymlinksInPath().path)

        let applications = try folder("Applications")
        let destination = applications.appendingPathComponent("Fugue.app", isDirectory: true)
        let plan = installer().plan(source: app, folders: [applications])
        XCTAssertEqual(plan, .install(destination: destination, replacing: nil))
        let open = try ApplicationsInstall.carryOut(plan, source: app, program: .deck, launcherDefaults: { _ in self.defaults })
        XCTAssertEqual(open?.path, destination.appendingPathComponent(DeckLauncherInstaller.embeddedDeckPath).path)
        XCTAssertNil(InstallLocation.problem(of: destination), "the installed copy is an install")
        XCTAssertEqual(FugueInstall.buildOnDisk(of: destination), FugueInstall.buildOnDisk(of: app))
        XCTAssertTrue(FileManager.default.fileExists(atPath: applications.appendingPathComponent("Fugue Agents.app/Contents/Info.plist").path))
        // The copy can be replaced again later (an update), unlike the image's.
        try ApplicationsInstall.copyApp(from: app, to: destination)
    }

    // MARK: The alert's words

    func testTheAlertSaysWhatHappensAndOffersNoWayToRunFromTheImage() {
        let applications = URL(fileURLWithPath: "/Applications/Fugue.app")
        let own = URL(fileURLWithPath: "/Users/someone/Applications/Fugue.app")
        func message(_ plan: ApplicationsInstall.Plan, _ problem: InstallLocation.Problem = .readOnlyVolume,
                     _ program: ApplicationsInstall.Program = .terminal) -> ApplicationsInstallMessage {
            ApplicationsInstallMessage.message(for: plan, problem: problem, program: program, appName: "Fugue", home: "/Users/someone")
        }
        ServerSettingsLocalization.language = .english
        let fresh = message(.install(destination: applications, replacing: nil))
        XCTAssertEqual(fresh.title, "Move Fugue to Applications?")
        XCTAssertEqual(fresh.detail, "Fugue was opened from its disk image. It has to be in an Applications folder to keep its terminals running and to update itself. Fugue and Fugue Agents will be copied to /Applications and opened from there.")
        XCTAssertEqual(fresh.proceed, "Move to Applications and Open")
        XCTAssertEqual(fresh.quit, "Quit")

        let deck = message(.install(destination: own, replacing: .init(identifier: "x", build: "42")), .translocated, .deck)
        XCTAssertEqual(deck.detail, "Fugue Agents was opened from where it was downloaded, and macOS runs it from a temporary read-only copy. It has to be in an Applications folder to keep its terminals running and to update itself. Fugue and Fugue Agents will be copied to ~/Applications and opened from there.\n\nThis replaces the Fugue that is there now (build 42).")

        let running = message(.openExisting(applications, reason: .terminalAppRunning), .readOnlyVolume, .deck)
        XCTAssertEqual(running.title, "Fugue is already installed and running")
        XCTAssertEqual(running.detail, "Fugue Agents was opened from its disk image. The Fugue in /Applications is running, so it was not replaced. To update it, use Check for Updates in Fugue.")
        XCTAssertEqual(running.proceed, "Open Fugue Agents")
        XCTAssertEqual(message(.openExisting(applications, reason: .newerBuild)).proceed, "Open Fugue")

        // Where nothing can be installed, quitting is all there is.
        for plan in [ApplicationsInstall.Plan.blocked(.otherAppInTheWay(applications)), .blocked(.noWritableFolder), .blocked(.noInstallAround)] {
            let blocked = message(plan)
            XCTAssertNil(blocked.proceed)
            XCTAssertEqual(blocked.quit, "Quit")
            XCTAssertFalse(blocked.title.isEmpty)
        }
        XCTAssertTrue(message(.blocked(.otherAppInTheWay(applications))).detail.contains("/Applications/Fugue.app"))
    }

    func testEveryLineOfTheAlertIsInChineseToo() {
        let applications = URL(fileURLWithPath: "/Applications/Fugue.app")
        let plans: [ApplicationsInstall.Plan] = [
            .install(destination: applications, replacing: nil),
            .install(destination: applications, replacing: .init(identifier: "x", build: "42")),
            .install(destination: applications, replacing: .init(identifier: "x", build: nil)),
            .openExisting(applications, reason: .terminalAppRunning), .openExisting(applications, reason: .newerBuild),
            .blocked(.otherAppInTheWay(applications)), .blocked(.noWritableFolder), .blocked(.noInstallAround),
        ]
        func ascii(_ text: String) -> String {
            // What is left once names, paths and numbers are taken out must not be English prose.
            var rest = text
            for name in ["/Applications/Fugue.app", "Fugue Agents", "Fugue", "macOS", "/Applications", "42"] { rest = rest.replacingOccurrences(of: name, with: "") }
            return String(rest.unicodeScalars.filter { $0.isASCII && CharacterSet.letters.contains($0) })
        }
        for problem in [InstallLocation.Problem.readOnlyVolume, .translocated] {
            for program in [ApplicationsInstall.Program.terminal, .deck] {
                for plan in plans {
                    ServerSettingsLocalization.language = .simplifiedChinese
                    let message = ApplicationsInstallMessage.message(for: plan, problem: problem, program: program, appName: "Fugue", home: "/Users/someone")
                    for text in [message.title, message.detail, message.proceed ?? "", message.quit] {
                        XCTAssertEqual(ascii(text), "", "\(plan): \(text)")
                    }
                    XCTAssertFalse(message.detail.contains("。 "), "Chinese sentences follow each other without a space: \(message.detail)")
                }
            }
        }
        ServerSettingsLocalization.language = .simplifiedChinese
        let fresh = ApplicationsInstallMessage.message(for: plans[0], problem: .readOnlyVolume, program: .deck, appName: "Fugue")
        XCTAssertEqual(fresh.title, "要将 Fugue 移到“应用程序”文件夹吗？")
        XCTAssertEqual(fresh.detail, "Fugue Agents 是从磁盘映像中直接打开的。它需要放在“应用程序”文件夹中，才能让终端持续运行并自动更新。Fugue 和 Fugue Agents 将被拷贝到 /Applications，并从那里打开。")
        XCTAssertEqual(fresh.proceed, "移到“应用程序”并打开")
        XCTAssertEqual(fresh.quit, "退出")
    }
}
