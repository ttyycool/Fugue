import Darwin
import Foundation
import XCTest
@testable import FugueDeck
import FugueTestDefaults

/// Remote hosts reaching this Mac's terminals through Deck (`fugue --host mac` on a devbox).
final class DeckPeerBridgeTests: XCTestCase {
    func testOnlyListingReadingAndTypingPassAndEachNamesItsTerminal() throws {
        XCTAssertEqual(try DeckPeerBridge.sanitized(["op": "list", "block": "x"]) as NSDictionary, ["op": "list"])
        XCTAssertEqual(
            try DeckPeerBridge.sanitized(["op": "send", "block": "block:1", "text": "hi\r", "command": ["rm"]]) as NSDictionary,
            ["op": "send", "block": "block:1", "text": "hi\r"])
        XCTAssertEqual(try DeckPeerBridge.sanitized(["op": "capture", "block": "block:1"]) as NSDictionary, ["op": "capture", "block": "block:1"])
        for refused: [String: Any] in [
            ["op": "kill", "block": "block:1"],
            ["op": "new", "command": ["sh"]],
            ["op": "call", "method": "block.write"],
            ["op": "send", "text": "hi"],
            ["op": "capture"],
            ["op": "send-key", "block": "block:1"],
            ["block": "block:1"],
        ] {
            XCTAssertThrowsError(try DeckPeerBridge.sanitized(refused), "\(refused)")
        }
    }

    func testHostsSavedBeforeThePermissionExistedDecodeWithItOff() throws {
        let old = #"[{"id":"r","name":"d","isLocal":false,"url":"http://x:1","token":""}]"#
        let decoded = try JSONDecoder().decode([DeckHostConfig].self, from: Data(old.utf8))
        XCTAssertEqual(decoded.first?.allowPeerControl, false)
        var allowed = decoded[0]
        allowed.allowPeerControl = true
        let round = try JSONDecoder().decode(DeckHostConfig.self, from: JSONEncoder().encode(allowed))
        XCTAssertTrue(round.allowPeerControl)
    }

    /// The whole path: a real fugue-server (the devbox's), Deck's client registered as `mac`, this
    /// Mac's fugue-server (the mock's, answering the `control` RPC), and the devbox-side CLI
    /// (`fugue-server ctl --host mac`). No Fugue Terminal app is involved.
    func testADevboxCommandReachesThisMacsFugueThroughDeck() async throws {
        let server = TestServerBinary.url(.debug).path
        guard FileManager.default.isExecutableFile(atPath: server) else {
            throw XCTSkip("build server/ first (cargo build -p fugue-server)")
        }
        let dir = "/tmp/fg-dpb-\(UUID().uuidString.prefix(6))"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let port = 40_000 + Int.random(in: 0..<20_000)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: server)
        proc.arguments = ["--state-dir", dir, "--http-bind", "127.0.0.1:\(port)", "--auth-token", "tok", "--relay", "none"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        defer { proc.terminate() }

        // This Mac's fugue-server, answering `list` and recording what reached it.
        let mac = try MockLocalControlServer()
        defer { mac.stop() }
        mac.seedSession(id: "session:M", label: "M", windows: [
            .init(id: "window:M", label: "mac-tab", blockID: "block:M", programName: "claude", title: "claude", cwd: "/tmp", statusState: nil),
        ])
        let macServer = DeckServerClient(host: .localMac, localSocketPath: mac.serverSocketPath)
        try await macServer.connect()
        defer { macServer.disconnect() }

        let host = DeckHostConfig(id: "r", name: "test", isLocal: false, url: "http://127.0.0.1:\(port)", token: "tok")
        let client = DeckServerClient(host: host)
        var connected = false
        for _ in 0..<50 where !connected {
            do { try await client.connect(); connected = true } catch { try await Task.sleep(nanoseconds: 100_000_000) }
        }
        XCTAssertTrue(connected)
        defer { client.disconnect() }
        client.onPeerRequest = { id, request in
            nonisolated(unsafe) let request = request
            Task.detached {
                try? await client.replyToPeerRequest(id: id, result: await DeckPeerBridge.answer(request, server: macServer))
            }
        }
        try await client.registerPeer(name: DeckPeerBridge.peerName)

        func cli(_ args: [String]) async throws -> (Int32, String, String) {
            try await Task.detached {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: server)
                p.arguments = ["ctl"] + args
                // The test's server and an empty remotes file; never a running Fugue's sockets.
                p.environment = ["FUGUE_SERVER_SOCKET": dir + "/server.sock", "FUGUE_STATE_DIR": dir,
                                 "FUGUE_REMOTES_FILE": dir + "/remotes.json"]
                let out = Pipe(), err = Pipe()
                p.standardOutput = out
                p.standardError = err
                try p.run()
                p.waitUntilExit()
                return (p.terminationStatus,
                        String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
                        String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
            }.value
        }

        // `block ls` lists terminals (`ls` lists workspaces, as on the Mac).
        let (code, out, err) = try await cli(["--host", "mac", "block", "ls"])
        XCTAssertEqual(code, 0, err)
        XCTAssertTrue(out.contains("block:M"), out)
        let (sendCode, _, sendErr) = try await cli(["--host", "mac", "send", "-b", "block:M", "--enter", "hello"])
        XCTAssertEqual(sendCode, 0, sendErr)
        let (killCode, _, killErr) = try await cli(["--host", "mac", "send-key", "ctrl+c"])
        XCTAssertEqual(killCode, 1, "the devbox CLI refuses typing without -b before asking")
        XCTAssertTrue(killErr.contains("needs -b"), killErr)

        let seen = mac.recordedOps.filter { $0["op"] != nil }
        // `--enter`: the text, then Return as its own key press (agents take text+Return as a paste).
        XCTAssertEqual(seen.map { $0["op"] as? String }, ["list", "send", "send-key"])
        XCTAssertEqual(seen[1]["text"] as? String, "hello")
        XCTAssertEqual(seen.last?["text"] as? String, "enter")
    }
}
