import Foundation
import FugueControlProtocol
import XCTest
@testable import Fugue

/// `scripts/build.sh --dev` pins a state directory in Info.plist (`FugueStateDirectory`). These tests cover
/// how the app and its bundled CLI resolve it, and that bundles without the key behave exactly as before.
final class DevBuildIsolationTests: XCTestCase {
    private var temporaryRoots: [URL] = []

    override func tearDown() {
        for root in temporaryRoots { try? FileManager.default.removeItem(at: root) }
        temporaryRoots = []
        super.tearDown()
    }

    private func makeTemporaryRoot(_ prefix: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        temporaryRoots.append(root)
        return root
    }

    /// The variables a shell in another Fugue's pane (for example the installed app) carries.
    private let otherInstanceTerminal: [String: String] = [
        "FUGUE_SOCKET": "/tmp/fugue-501/52344.sock",
        "FUGUE_PANE": "DC9ECA42-9D50-4843-AE14-FBBBA9ADE12E",
        "FUGUE_SESSION": "session:5B243526-58B8-4B2D-98A0-767DEB0E4C56",
        "FUGUE_TAB": "tab:1",
        "FUGUE_CLI": "/Applications/Fugue.app/Contents/Resources/bin/fugue",
        "FUGUE_STATE_DIR": "/tmp/another-fugue-state",
        "PATH": "/usr/bin:/bin",
    ]

    func testStateDirectoryPrecedenceIsFlagThenPinThenInheritedVariable() {
        let inherited = ["FUGUE_STATE_DIR": "/tmp/inherited"]
        XCTAssertEqual(FugueStateDirectory.rawPath(flag: "/tmp/flag", pinned: "/tmp/pin", environment: inherited), "/tmp/flag")
        XCTAssertEqual(FugueStateDirectory.rawPath(flag: nil, pinned: "/tmp/pin", environment: inherited), "/tmp/pin")
        XCTAssertEqual(FugueStateDirectory.rawPath(flag: nil, pinned: nil, environment: inherited), "/tmp/inherited")
        XCTAssertEqual(FugueStateDirectory.rawPath(flag: "", pinned: "", environment: ["FUGUE_STATE_DIR": "/tmp/inherited"]), "/tmp/inherited")
        XCTAssertNil(FugueStateDirectory.rawPath(flag: nil, pinned: nil, environment: [:]))
    }

    func testOnlyBundlesThatPinAStateDirectoryChangeHowALaunchResolvesIt() throws {
        let inherited = ["FUGUE_STATE_DIR": "/tmp/inherited"]
        let production: [String: Any] = ["CFBundleIdentifier": "local.fugue.terminal"]
        let dev: [String: Any] = [
            "CFBundleIdentifier": "local.fugue.dev",
            FugueStateDirectory.pinnedInfoPlistKey: "  ~/Library/Application Support/Fugue Dev\n",
        ]
        XCTAssertEqual(FugueStateDirectory.pinnedRawPath(infoDictionary: dev), "~/Library/Application Support/Fugue Dev")
        XCTAssertNil(FugueStateDirectory.pinnedRawPath(infoDictionary: production))
        XCTAssertNil(FugueStateDirectory.pinnedRawPath(infoDictionary: [FugueStateDirectory.pinnedInfoPlistKey: "   "]))
        XCTAssertNil(FugueStateDirectory.pinnedRawPath(infoDictionary: nil))

        // Without a pin a launch resolves exactly as before: --state-dir, else FUGUE_STATE_DIR, else none.
        XCTAssertEqual(try FugueStateDirectory.launchRawPath(arguments: ["Fugue"], environment: inherited, infoDictionary: production), "/tmp/inherited")
        XCTAssertNil(try FugueStateDirectory.launchRawPath(arguments: ["Fugue", "--cwd", "/tmp"], environment: [:], infoDictionary: production))
        XCTAssertEqual(try FugueStateDirectory.launchRawPath(arguments: ["Fugue", "--state-dir", "/tmp/flag"], environment: inherited, infoDictionary: production), "/tmp/flag")

        // A pinned build ignores an inherited FUGUE_STATE_DIR but still honours an explicit --state-dir.
        XCTAssertEqual(try FugueStateDirectory.launchRawPath(arguments: ["FugueDev", "--cwd", "/tmp"], environment: inherited, infoDictionary: dev),
                       "~/Library/Application Support/Fugue Dev")
        XCTAssertEqual(try FugueStateDirectory.launchRawPath(arguments: ["FugueDev", "--state-dir=/tmp/flag"], environment: inherited, infoDictionary: dev), "/tmp/flag")

        // The private debug harness keeps its own isolation, so the pin does not apply there.
        XCTAssertNil(try FugueStateDirectory.launchRawPath(arguments: ["FugueDev", "--debug-socket", "/tmp/session/control.sock"], environment: [:], infoDictionary: dev))
        XCTAssertThrowsError(try FugueStateDirectory.launchRawPath(arguments: ["FugueDev", "--state-dir"], environment: [:], infoDictionary: dev))
    }

    /// A pinned bundle with its CLI at `Contents/Resources/bin/fugue`, the path the app exports as `FUGUE_CLI`.
    private func makeDevBundle() throws -> (bundle: URL, cli: String) {
        let root = try makeTemporaryRoot("fugue-dev-app")
        let bundle = root.appendingPathComponent("FugueDev.app", isDirectory: true)
        let bin = bundle.appendingPathComponent("Contents/Resources/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let cli = bin.appendingPathComponent("fugue")
        try Data("#!/bin/sh\n".utf8).write(to: cli)
        XCTAssertEqual(chmod(cli.path, 0o755), 0)
        return (bundle, cli.path)
    }

    func testPinnedCLIOutsideItsOwnAppsTerminalsUsesThePinnedDirectory() throws {
        let state = try makeTemporaryRoot("fugue-dev-state")
        let (_, ownCLI) = try makeDevBundle()
        let ownSocket = try FugueStateDirectory.resolve(rawPath: state.path, create: false)
            .appendingPathComponent("control.sock").path

        let pinned = FugueStateDirectory.environment(otherInstanceTerminal, pinnedTo: state.path, ownCLI: ownCLI)
        XCTAssertEqual(pinned["FUGUE_STATE_DIR"], state.path)
        for key in ["FUGUE_SOCKET", "FUGUE_PANE", "FUGUE_SESSION", "FUGUE_TAB", "FUGUE_CLI"] {
            XCTAssertNil(pinned[key], "\(key) belongs to the other instance")
        }
        XCTAssertEqual(pinned["PATH"], "/usr/bin:/bin")
        // Discovery now lands on the pinned app's socket instead of the inherited one (path logic only).
        XCTAssertEqual(try UnixLineControlClient.discover(environment: pinned), ownSocket)
        XCTAssertEqual(try UnixLineControlClient.discover(environment: otherInstanceTerminal), "/tmp/fugue-501/52344.sock")

        // A pane variable without FUGUE_CLI cannot be attributed to this app, so it is dropped too.
        XCTAssertNil(FugueStateDirectory.environment(["FUGUE_PANE": "PANE"], pinnedTo: state.path, ownCLI: ownCLI)["FUGUE_PANE"])
        // Without its own CLI to compare against (an unpackaged binary), no terminal counts as its own.
        XCTAssertNil(FugueStateDirectory.environment(otherInstanceTerminal, pinnedTo: state.path, ownCLI: nil)["FUGUE_SOCKET"])
        // Bundles without a pin keep the environment untouched.
        XCTAssertEqual(FugueStateDirectory.environment(otherInstanceTerminal, pinnedTo: nil, ownCLI: ownCLI), otherInstanceTerminal)
    }

    func testPinnedCLIInItsOwnAppsTerminalKeepsAddressingThatInstance() throws {
        let state = try makeTemporaryRoot("fugue-dev-state")
        let explicit = try makeTemporaryRoot("fugue-dev-explicit")
        let (bundle, ownCLI) = try makeDevBundle()
        // FUGUE_CLI reached through a symlink still names the same CLI.
        let link = bundle.deletingLastPathComponent().appendingPathComponent("fugue-link")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: ownCLI)

        // A terminal of an instance launched with an explicit --state-dir (or by the debug harness).
        let explicitTerminal = [
            "FUGUE_CLI": link.path,
            "FUGUE_SOCKET": explicit.appendingPathComponent("control.sock").path,
            "FUGUE_STATE_DIR": explicit.path,
            "FUGUE_PANE": "PANE",
            "FUGUE_SESSION": "session:S",
            "FUGUE_TAB": "tab:2",
        ]
        XCTAssertEqual(FugueStateDirectory.environment(explicitTerminal, pinnedTo: state.path, ownCLI: ownCLI), explicitTerminal)

        // A terminal of the default, pinned instance is left alone as well.
        let ownSocket = try FugueStateDirectory.resolve(rawPath: state.path, create: false)
            .appendingPathComponent("control.sock").path
        let defaultTerminal = ["FUGUE_CLI": ownCLI, "FUGUE_SOCKET": ownSocket, "FUGUE_PANE": "PANE"]
        XCTAssertEqual(FugueStateDirectory.environment(defaultTerminal, pinnedTo: state.path, ownCLI: ownCLI), defaultTerminal)
    }

    func testPinnedCLIInstallsAgentIntegrationsUnderTheStateDirectoryItAddresses() throws {
        let state = try makeTemporaryRoot("fugue-dev-pinned")
        let other = try makeTemporaryRoot("fugue-dev-other")
        let explicit = try makeTemporaryRoot("fugue-dev-explicit")
        let (bundle, ownCLI) = try makeDevBundle()
        final class Captured: @unchecked Sendable { var stateDirectory: URL?; var calls = 0 }

        func installRoot(pinned: String?, terminal: [String: String]) -> URL? {
            let captured = Captured()
            let status = ControlCLIRunner.run(
                rawArguments: ["skill", "status"],
                environment: terminal,
                delegates: ControlCLIDelegates(
                    localBundleInfo: { FugueAppBundleInfo(bundleURL: bundle, pinnedStateDirectory: pinned) },
                    runAgentIntegration: { _, stateDirectory in
                        captured.stateDirectory = stateDirectory
                        captured.calls += 1
                        return 0
                    }
                )
            )
            XCTAssertEqual(status, 0)
            XCTAssertEqual(captured.calls, 1)
            return captured.stateDirectory
        }
        func resolved(_ url: URL) throws -> String { try FugueStateDirectory.resolve(rawPath: url.path, create: false).path }

        var foreign = otherInstanceTerminal
        foreign["FUGUE_STATE_DIR"] = other.path
        // In another Fugue's terminal the pinned directory wins over the inherited FUGUE_STATE_DIR.
        XCTAssertEqual(installRoot(pinned: state.path, terminal: foreign)?.path, try resolved(state))
        // Unpinned builds keep using the inherited FUGUE_STATE_DIR, as before.
        XCTAssertEqual(installRoot(pinned: nil, terminal: foreign)?.path, try resolved(other))
        // In its own app's terminal of an explicit --state-dir instance, that instance's directory is used.
        let own = ["FUGUE_CLI": ownCLI, "FUGUE_STATE_DIR": explicit.path,
                   "FUGUE_SOCKET": explicit.appendingPathComponent("control.sock").path]
        XCTAssertEqual(installRoot(pinned: state.path, terminal: own)?.path, try resolved(explicit))
    }

    func testDevBuildAnswersItsOwnURLSchemeWhileProductionKeepsFugue() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let production = try XCTUnwrap(NSDictionary(contentsOf: root.appendingPathComponent("Resources/Info.plist")) as? [String: Any])
        XCTAssertEqual(AppDelegate.handledURLSchemes(infoDictionary: production), ["fugue"])

        // What scripts/build.sh --dev writes in place of the production URL type.
        let dev: [String: Any] = ["CFBundleURLTypes": [[
            "CFBundleTypeRole": "Viewer", "CFBundleURLName": "local.fugue.dev", "CFBundleURLSchemes": ["fugue-dev"],
        ]]]
        XCTAssertEqual(AppDelegate.handledURLSchemes(infoDictionary: dev), ["fugue", "fugue-dev"])
        // Bundles that declare nothing (QA, Debug, unpackaged) still answer an explicitly delivered fugue:// URL.
        XCTAssertEqual(AppDelegate.handledURLSchemes(infoDictionary: nil), ["fugue"])
        XCTAssertEqual(AppDelegate.handledURLSchemes(infoDictionary: ["CFBundleURLTypes": [["CFBundleURLSchemes": ["FUGUE-DEV"]]]]),
                       ["fugue", "fugue-dev"])
        XCTAssertFalse(AppDelegate.handledURLSchemes(infoDictionary: dev).contains("http"))
    }

    func testBundleLocatorReadsTheDevBuildsPinAndExecutable() throws {
        let root = try makeTemporaryRoot("fugue-dev-bundle")

        func makeBundle(_ name: String, plist: [String: Any], executable: String) throws -> URL {
            let app = root.appendingPathComponent("\(name).app", isDirectory: true)
            let macOS = app.appendingPathComponent("Contents/MacOS", isDirectory: true)
            let bin = app.appendingPathComponent("Contents/Resources/bin", isDirectory: true)
            try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                .write(to: app.appendingPathComponent("Contents/Info.plist"))
            for file in [macOS.appendingPathComponent(executable), bin.appendingPathComponent("fugue")] {
                try Data("#!/bin/sh\n".utf8).write(to: file)
                XCTAssertEqual(chmod(file.path, 0o755), 0)
            }
            return app
        }

        let pin = "~/Library/Application Support/Fugue Dev"
        let dev = try makeBundle("FugueDev", plist: [
            "CFBundleIdentifier": "local.fugue.dev",
            "CFBundleExecutable": "FugueDev",
            FugueStateDirectory.pinnedInfoPlistKey: pin,
        ], executable: "FugueDev")
        let located = FugueAppBundleLocator.locate(executablePath: dev.appendingPathComponent("Contents/Resources/bin/fugue").path)
        XCTAssertEqual(located.pinnedStateDirectory, pin)
        XCTAssertEqual(located.guiExecutableURL?.path,
                       FugueAppBundleLocator.canonicalPath(dev.appendingPathComponent("Contents/MacOS/FugueDev").path))

        // A dev bundle whose Info.plist lacks CFBundleExecutable still finds its FugueDev binary.
        let unnamed = try makeBundle("Unnamed", plist: [FugueStateDirectory.pinnedInfoPlistKey: pin], executable: "FugueDev")
        let fallback = FugueAppBundleLocator.locate(executablePath: unnamed.appendingPathComponent("Contents/Resources/bin/fugue").path)
        XCTAssertEqual(fallback.guiExecutableURL?.path,
                       FugueAppBundleLocator.canonicalPath(unnamed.appendingPathComponent("Contents/MacOS/FugueDev").path))

        // Production-style bundles carry no pin.
        let production = try makeBundle("Fugue", plist: ["CFBundleIdentifier": "local.fugue.terminal", "CFBundleExecutable": "Fugue"],
                                        executable: "Fugue")
        XCTAssertNil(FugueAppBundleLocator.locate(executablePath: production.appendingPathComponent("Contents/Resources/bin/fugue").path)
            .pinnedStateDirectory)
    }
}
