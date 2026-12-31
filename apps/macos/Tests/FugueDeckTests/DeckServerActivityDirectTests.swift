import Foundation
import XCTest
@testable import FugueDeck
import FugueTestDefaults

/// Deck against a real fugue-server (the debug build in `server/target/debug`): a host Deck
/// reaches itself gets the server's activity straight from it (`server.state`, the
/// `block.activity_changed` event, `server.version` features), and the background parity cases
/// both apps share come out of the server as Deck's rows show them.
@MainActor
final class DeckServerActivityDirectTests: XCTestCase {
    private typealias Server = DeckTestFugueServer

    /// A host Deck connects to itself: its rows, its events, `block.mark_seen` and
    /// `block.prompt_sent` all go straight to that server.
    func testADirectHostShowsItsServersActivity() async throws {
        let server = try Server.startServer()
        defer { server.stop() }
        let empty = "/tmp/fg-dact-ctl-\(UUID().uuidString.prefix(6))"
        try FileManager.default.createDirectory(atPath: empty, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: empty) }
        let store = DeckStore(autoStart: false, localControlDirectory: empty)
        store.deckIsInFront = { false }
        defer { store.shutdownAllTransports() }

        // The agent reports working, then done a moment later, and keeps running (as `sleep`).
        let go = server.dir + "/go"
        let client = try await Server.connectedClient(server)
        defer { client.disconnect() }
        // Perl, not a shell: Deck lists no plain shell as an agent's tab.
        let script = "$| = 1; print \"\\e]7501;state=working:app=claude-code\\a\"; select(undef, undef, undef, 0.1) until -e '\(go)'; "
            + "print \"\\e]7501;state=done:app=claude-code\\a\"; sleep 600;"
        let created = try await client.rpcRaw(method: "session.create", params: ["cwd": server.dir, "command": Server.rawInput(["/usr/bin/perl", "-e", script])])
        let session = try XCTUnwrap(JSONSerialization.jsonObject(with: created) as? [String: Any])
        let window = try XCTUnwrap((session["windows"] as? [[String: Any]])?.first)
        let blockID = try XCTUnwrap((window["blocks"] as? [[String: Any]])?.first?["block_id"] as? String)

        let hostID = await store.attachTestRemoteHost(name: "dact", url: "http://127.0.0.1:\(server.port)", token: "tok")
        XCTAssertTrue(store.directServerFeatures[hostID]?.contains("activity.v1") == true, "server.version lists it")
        let key = DeckStore.threadKey(hostID: hostID, sessionID: try XCTUnwrap(session["session_id"] as? String),
                                      windowID: try XCTUnwrap(window["window_id"] as? String))
        try await Server.waitUntil("listed working") {
            await store.refreshHostState(id: hostID)
            return store.threadActivityByKey[key] == .working
        }
        XCTAssertEqual(store.serverActivityByKey[key]?.source, "native")

        // Done arrives by the server's event (and the listing it wakes): unread, as no client showed it.
        final class Heard: @unchecked Sendable {
            private let lock = NSLock()
            private var list: [DeckActivityChange] = []
            func add(_ change: DeckActivityChange) { lock.lock(); list.append(change); lock.unlock() }
            var all: [DeckActivityChange] { lock.lock(); defer { lock.unlock() }; return list }
        }
        let heard = Heard()
        let watcher = try await Server.connectedClient(server)
        defer { watcher.disconnect() }
        watcher.onActivityChange = { heard.add($0) }
        FileManager.default.createFile(atPath: go, contents: Data())
        try await Server.waitUntil("done") { store.threadActivityByKey[key] == .done }
        XCTAssertTrue(store.unreadCompletedThreads.contains(key))
        try await Server.waitUntil("the event") { heard.all.contains { $0.blockID == blockID && $0.activity.phase == .done } }
        let done = try XCTUnwrap(heard.all.last { $0.activity.phase == .done })
        XCTAssertEqual(done.windowActivity?.phase, .done)
        XCTAssertFalse(done.activity.seen)

        // Shown while Deck is in front: seen on the server, for every client.
        store.deckIsInFront = { true }
        let sid = try XCTUnwrap(session["session_id"] as? String)
        store.selectThread(hostID: hostID, sessionID: sid, windowID: try XCTUnwrap(window["window_id"] as? String))
        try await Server.waitUntil("seen on the server") {
            let state = try await client.fetchState()
            return state.sessions.flatMap(\.windows).flatMap(\.blocks).first { $0.block_id == blockID }?.activity?.seen == true
        }
        try await Server.waitUntil("Deck's dot follows") {
            await store.refreshHostState(id: hostID)
            return !store.unreadCompletedThreads.contains(key)
        }
        XCTAssertEqual(store.threadActivityByKey[key], .done, "seen, the row stays done (D1)")

        // A prompt on its way: the server holds the tab working, Deck holds nothing.
        XCTAssertTrue(store.serverHoldsSentPrompts(threadKey: key, blockID: blockID))
        let held = await store.notifyPromptSent(blockID: blockID, text: "hello")
        XCTAssertTrue(held)
        XCTAssertEqual(store.threadActivityByKey[key], .working)
        XCTAssertEqual(store.serverActivityByKey[key]?.working?.sub, .pending_prompt)
        XCTAssertNil(store.sentPromptsAwaitingStart[key])
    }
}

/// A real fugue-server (the debug build in `server/target/debug`) for tests that need one.
@MainActor
enum DeckTestFugueServer {
    final class RunningServer {
        let process: Process
        let dir: String
        let port: Int
        init(process: Process, dir: String, port: Int) {
            self.process = process
            self.dir = dir
            self.port = port
        }
        func stop() {
            process.terminate()
            process.waitUntilExit()
            try? FileManager.default.removeItem(atPath: dir)
        }
    }

    /// `command` as a stand-in agent's: started reading its input raw (no line editing, no echo),
    /// as an agent's terminal UI does, and keeping its name and arguments. The server names a
    /// tab's agent only once its program has; one that only prints (`codex update`) is none.
    nonisolated static func rawInput(_ command: [String]) -> [String] {
        ["/bin/sh", "-c", "stty -icanon -echo; exec \"$0\" \"$@\""] + command
    }

    /// The same typed at a shell's prompt, as one line (for words without quotes or spaces).
    nonisolated static func rawInputLine(_ command: [String]) -> String {
        "sh -c 'stty -icanon -echo; exec \"$0\" \"$@\"' " + command.joined(separator: " ")
    }

    /// `environment`: set for the server over this process's (a fake HOME, a PATH with stub agents).
    static func startServer(filePath: String = #filePath, environment: [String: String] = [:]) throws -> RunningServer {
        let serverBin = TestServerBinary.url(.debug).path
        guard FileManager.default.isExecutableFile(atPath: serverBin) else {
            throw XCTSkip("build server/ first (cargo build --bin fugue-server)")
        }
        let dir = "/tmp/fg-dact-\(UUID().uuidString.prefix(6))"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let port = 40_000 + Int.random(in: 0..<20_000)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: serverBin)
        proc.arguments = ["--state-dir", dir, "--http-bind", "127.0.0.1:\(port)", "--auth-token", "tok", "--relay", "none"]
        if !environment.isEmpty {
            proc.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        }
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        return RunningServer(process: proc, dir: dir, port: port)
    }

    static func connectedClient(_ server: RunningServer) async throws -> DeckServerClient {
        let host = DeckHostConfig(id: "r", name: "test", isLocal: false, url: "http://127.0.0.1:\(server.port)", token: "tok")
        let client = DeckServerClient(host: host)
        // The first server of a run is a fresh copy of the program, which macOS scans for seconds.
        for _ in 0..<250 {
            do { try await client.connect(); return client } catch { try await Task.sleep(nanoseconds: 100_000_000) }
        }
        XCTFail("the server did not come up")
        throw XCTSkip("no server")
    }

    /// An OSC 7501 report as `printf` prints it (msg and title in base64).
    static func osc(_ id: String, _ record: [String: Any]) -> String {
        var pairs = ["state=\(record["state"] as? String ?? "idle")"]
        if !id.isEmpty { pairs.append("id=\(id)") }
        if let kind = record["kind"] as? String { pairs.append("kind=\(kind)") }
        if let app = record["app"] as? String { pairs.append("app=\(app)") }
        for (key, field) in [("msg", "msg"), ("title", "title")] {
            if let text = record[key] as? String, !text.isEmpty {
                pairs.append("\(field)=\(Data(text.utf8).base64EncodedString())")
            }
        }
        return "\\033]7501;\(pairs.joined(separator: ":"))\\007"
    }

    static func waitUntil(_ what: String, timeout: TimeInterval = 8, _ condition: () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while try await !condition() {
            if Date() > deadline { XCTFail("timed out: \(what)"); return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

}

extension DeckStore {
    /// Tests: a remote host shown and connected as if this Mac's server listed it (the list
    /// itself is `DeckServerFinishTests`'), without a local server to keep it.
    func attachTestRemoteHost(name: String, url: String, token: String, kind: String? = nil) async -> String {
        let id = UUID().uuidString
        hosts.append(DeckHostRuntime(config: DeckHostConfig(id: id, name: name, isLocal: false, url: url, token: token, kind: kind)))
        await connectHost(id: id)
        return id
    }
}
