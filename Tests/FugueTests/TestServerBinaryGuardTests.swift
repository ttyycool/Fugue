import FugueTestDefaults
import XCTest

/// Tests run `fugue-server` only from a copy staged outside the checkout (`TestServerBinary`):
/// the checkout may be in a folder macOS guards, and a server there that answers for itself asks
/// the user for it.
final class TestServerBinaryGuardTests: XCTestCase {
    private static let testsRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

    /// Every Swift file under Tests/ but the helpers, with its lines.
    private func testSources() throws -> [(name: String, lines: [String])] {
        let helper = Self.testsRoot.appendingPathComponent("FugueTestDefaults").path + "/"
        let files = try XCTUnwrap(FileManager.default.enumerator(at: Self.testsRoot, includingPropertiesForKeys: nil))
        var out: [(String, [String])] = []
        for case let url as URL in files where url.pathExtension == "swift" && !url.path.hasPrefix(helper) {
            let text = try String(contentsOf: url, encoding: .utf8)
            out.append((String(url.path.dropFirst(Self.testsRoot.path.count + 1)), text.components(separatedBy: "\n")))
        }
        return out
    }

    /// A build of the checkout named again (`server/target/...`, `dist/`), or found by the apps'
    /// own lookup, which tries the checkout's builds from the working directory.
    func testNoTestNamesTheCheckoutsServerBuild() throws {
        // Split, so this file does not name them.
        let needles = [
            "\"server" + "/target/",
            "\"dist" + "/Fugue.app/Contents/",
            "FugueServerClient" + ".resolveServerBinary(",
            "DeckLocalServer" + ".binary(",
        ]
        var offenders: [String] = []
        for (name, lines) in try testSources() {
            for (index, line) in lines.enumerated() where needles.contains(where: { line.contains($0) }) {
                offenders.append("\(name):\(index + 1)")
            }
        }
        XCTAssertEqual(offenders, [], "Run TestServerBinary.url(_:) / firstBuilt(_:), a copy staged outside the checkout")
    }

    /// The apps' launchers start the server answering for itself, with this process's working
    /// directory and environment: a test that calls one does it in an `IsolatedProcessScope`.
    func testTestsThatStartTheServerAsTheAppsDoIsolateIt() throws {
        let launchers = ["DeckLocalServer.ensureRunning(", ".connectOrLaunch(", ".start(binary:"]
        var offenders: [String] = []
        for (name, lines) in try testSources() where !lines.contains(where: { $0.contains("IsolatedProcessScope(") }) {
            for (index, line) in lines.enumerated() where launchers.contains(where: { line.contains($0) }) {
                offenders.append("\(name):\(index + 1)")
            }
        }
        XCTAssertEqual(offenders, [], "Start it inside IsolatedProcessScope(directory:overrides:) with FUGUE_SERVER_BIN a staged copy")
    }

    func testTheStagedServerLivesOutsideTheCheckout() throws {
        let checkout = TestServerBinary.repositoryRoot.path
        XCTAssertTrue(TestServerBinary.isInsideRepository(checkout + "/server/target/debug/fugue-server"))
        XCTAssertTrue(TestServerBinary.isInsideRepository(checkout + "/server/target/../target/release/fugue-server"))
        XCTAssertFalse(TestServerBinary.isInsideRepository("/tmp/fugue-test-server/1/debug/bin/fugue-server"))
        XCTAssertFalse(TestServerBinary.isInsideRepository(checkout + "-other/fugue-server"))
        guard let staged = TestServerBinary.firstBuilt() else { throw XCTSkip("fugue-server is not built (cargo build -p fugue-server)") }
        XCTAssertFalse(TestServerBinary.isInsideRepository(staged.path), staged.path)
        XCTAssertEqual(TestServerBinary.firstBuilt(), staged, "staged once, then the same file")
        // Nothing it loads comes from the checkout: no build-time LC_RPATH, the library beside it.
        let otool = Process()
        otool.executableURL = URL(fileURLWithPath: "/usr/bin/otool")
        otool.arguments = ["-l", staged.path]
        let pipe = Pipe()
        otool.standardOutput = pipe
        try otool.run()
        let loads = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        otool.waitUntilExit()
        XCTAssertFalse(loads.contains(checkout), "a load command names the checkout")
    }
}
