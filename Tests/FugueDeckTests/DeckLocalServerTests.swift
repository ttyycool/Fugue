import Darwin
import XCTest
@testable import FugueDeck
import FugueTestDefaults

/// Deck embedded in Fugue.app finds the server and the terminal through the app around it.
final class DeckLocalServerTests: XCTestCase {
    func testDeckKnowsTheFugueAppItIsEmbeddedIn() {
        let embedded = URL(fileURLWithPath: "/Applications/Fugue.app/Contents/Applications/Fugue Agents.app")
        XCTAssertEqual(DeckLocalServer.containingFugueApp(of: embedded)?.path, "/Applications/Fugue.app")
        XCTAssertNil(DeckLocalServer.containingFugueApp(of: URL(fileURLWithPath: "/Applications/Fugue Agents.app")))
        XCTAssertNil(DeckLocalServer.containingFugueApp(of: URL(fileURLWithPath: "/Users/me/Applications/Fugue Agents.app")))
    }

    func testTheEmbeddingAppsServerComesFirstAfterAnOverride() {
        let embedded = URL(fileURLWithPath: "/Volumes/X/Fugue.app/Contents/Applications/Fugue Agents.app")
        let plain = DeckLocalServer.binaryCandidates(bundleURL: embedded, environment: [:])
        // The server inside the helper's bundle (its own privacy identity) first, then the old place.
        XCTAssertEqual(plain.prefix(3), ["/Volumes/X/Fugue.app/Contents/Helpers/Fugue Server.app/Contents/MacOS/Fugue Server",
                                         "/Volumes/X/Fugue.app/Contents/Helpers/Fugue Server.app/Contents/MacOS/fugue-server",
                                         "/Volumes/X/Fugue.app/Contents/Helpers/fugue-server"])
        XCTAssertTrue(plain.contains("/Applications/Fugue.app/Contents/Helpers/fugue-server"))
        let overridden = DeckLocalServer.binaryCandidates(bundleURL: embedded, environment: ["FUGUE_SERVER_BIN": "/tmp/my-server"])
        XCTAssertEqual(overridden.prefix(2), ["/tmp/my-server", "/Volumes/X/Fugue.app/Contents/Helpers/Fugue Server.app/Contents/MacOS/Fugue Server"])
    }

    func testOnlyAListeningSocketCountsAsRunning() throws {
        let path = NSTemporaryDirectory() + "deck-ls-\(getpid()).sock"
        unlink(path)
        defer { unlink(path) }
        XCTAssertFalse(DeckLocalServer.isRunning(socketPath: path), "no socket file")

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            let bytes = Array(path.utf8); raw.copyBytes(from: bytes); raw[bytes.count] = 0
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertFalse(DeckLocalServer.isRunning(socketPath: path), "bound but not listening, like a stale socket file")
        XCTAssertEqual(listen(fd, 1), 0)
        XCTAssertTrue(DeckLocalServer.isRunning(socketPath: path))
        close(fd)
        XCTAssertFalse(DeckLocalServer.isRunning(socketPath: path), "the server quit and left its socket file")
    }

    /// Deck starts a real fugue-server when none answers, detached, in the state directory it uses.
    /// Deck starts it answering for itself, as the app does: a staged copy, in a scope that keeps
    /// the checkout and the user's shell out of what it inherits.
    func testDeckStartsTheServerWhenNoneRuns() throws {
        guard let binary = TestServerBinary.firstBuilt([.release, .debug])?.path else {
            throw XCTSkip("fugue-server is not built (cargo build -p fugue-server)")
        }
        // A short path: a Unix socket path must fit in 104 bytes.
        let stateDir = "/tmp/fdk-\(getpid())"
        try? FileManager.default.removeItem(atPath: stateDir)
        try FileManager.default.createDirectory(atPath: stateDir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let savedSocket = ProcessInfo.processInfo.environment["FUGUE_SERVER_SOCKET"]
        unsetenv("FUGUE_SERVER_SOCKET")
        let scope = IsolatedProcessScope(directory: URL(fileURLWithPath: stateDir),
                                         overrides: ["FUGUE_STATE_DIR": stateDir, "FUGUE_SERVER_BIN": binary])
        defer {
            scope.restore()
            if let savedSocket { setenv("FUGUE_SERVER_SOCKET", savedSocket, 1) }
            let pkill = Process()
            pkill.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
            pkill.arguments = ["-f", "--", "--state-dir \(stateDir)"]
            try? pkill.run(); pkill.waitUntilExit()
            try? FileManager.default.removeItem(atPath: stateDir)
        }
        XCTAssertFalse(DeckLocalServer.isRunning(socketPath: stateDir + "/server.sock"))
        XCTAssertTrue(DeckLocalServer.ensureRunning(timeout: 10), (try? String(contentsOfFile: stateDir + "/server.log", encoding: .utf8)) ?? "no log")
        XCTAssertTrue(DeckLocalServer.isRunning(socketPath: stateDir + "/server.sock"))
        XCTAssertTrue(DeckLocalServer.ensureRunning(timeout: 1), "a running server is used as is")
    }
}
