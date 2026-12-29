import XCTest
@testable import FugueDeck

@MainActor
final class DeckInterruptTests: XCTestCase {
    private let local = DeckHostConfig.localMac.id

    private func connected(_ server: MockLocalControlServer, program: String = "codex") async -> DeckStore {
        server.setListedFeatures(MockLocalControlServer.serverFeatures + [DeckServerFeatureName.codexAppServer])
        server.seedSession(id: "session:one", label: "work", windows: [
            .init(id: "window:one", label: "", blockID: "block:one", programName: program, title: program, cwd: "/tmp", statusState: "working"),
            .init(id: "window:two", label: "", blockID: "block:two", programName: "claude", title: "Claude", cwd: "/tmp", statusState: "working")
        ], captureText: "• Working (4s • esc to interrupt)")
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        await store.connectHost(id: local)
        store.selectThread(hostID: local, sessionID: "session:one", windowID: "window:one")
        return store
    }

    private func keys(_ server: MockLocalControlServer) -> [String] {
        server.recordedOps.compactMap { op in
            guard op["op"] as? String == "send-key", let block = op["block"] as? String, let key = op["text"] as? String else { return nil }
            return block + ":" + key
        }
    }

    func testUnhostedCodexGetsOneEscapeEvenAcrossATabSwitch() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let store = await connected(server)
        defer { store.shutdownAllTransports() }
        store.interruptAgent()
        store.interruptAgent()
        store.selectThread(hostID: local, sessionID: "session:one", windowID: "window:two")
        try await waitUntil(3) { !self.keys(server).isEmpty }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(keys(server), ["block:one:escape"])
    }

    func testOtherAgentsStillReceiveControlC() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let store = await connected(server, program: "claude")
        defer { store.shutdownAllTransports() }
        store.interruptAgent()
        try await waitUntil(3) { !self.keys(server).isEmpty }
        XCTAssertEqual(keys(server), ["block:one:ctrl+c"])
        // The server is told that it is a Stop: it deletes the prompt Claude Code puts back.
        let stop = server.recordedOps.first { $0["server_rpc"] as? String == "block.write" }
        XCTAssertEqual((stop?["params"] as? [String: Any])?["interrupt"] as? Bool, true)
        // Ctrl+C typed as a key is the user's own.
        store.sendRawInput("\u{03}")
        try await waitUntil(3) { self.keys(server).count == 2 }
        XCTAssertEqual(server.recordedOps.filter { $0["server_rpc"] as? String == "block.write" }.count, 1)
    }

    func testHostedInterruptNeverSendsAnotherKeyEvenWhenRejected() async throws {
        for reject in [false, true] {
            let server = try MockLocalControlServer()
            defer { server.stop() }
            server.hostedInterruptSucceeds = !reject
            let store = await connected(server)
            defer { store.shutdownAllTransports() }
            store.interruptAgent()
            try await waitUntil(3) { server.recordedOps.contains { $0["server_rpc"] as? String == "app_server.interrupt" } }
            try await Task.sleep(nanoseconds: 150_000_000)
            XCTAssertTrue(keys(server).isEmpty)
            XCTAssertEqual(store.toastMessage?.contains("中断失败"), reject)
        }
    }

    func testOwnServerLooksUpMissingTurnAndWaitsForCompletion() async throws {
        let store = DeckStore(autoStart: false, localControlDirectory: NSTemporaryDirectory() + "deck-int-" + UUID().uuidString)
        defer { store.shutdownAllTransports() }
        let thread = DeckAppServerThreadSummary(provider: .codex, threadID: "t", statusType: "active")
        let log = AppServerRequestLog()
        let client = makeStubCodexClient(log: log)
        client.stubResponder = { method, params in
            log.append(method, params)
            if method == "thread/read" { return ["thread": ["id": "t", "turns": [["id": "live", "status": "inProgress"]]]] }
            return [:]
        }
        store.appServerRuntimes = [DeckAppServerRuntime(provider: .codex, executablePath: "/usr/bin/false", isAvailable: true)]
        store.appServerRuntimes[0].threads = [thread]
        store.selectedAppServerThreadKey = thread.id
        store.appServerClients[.codex] = client
        store.threadActivityByKey[thread.id] = .working
        store.interruptAgent()
        try await waitUntil(3) { !log.all("turn/interrupt").isEmpty }
        XCTAssertEqual(log.all("turn/interrupt").first?["turnId"] as? String, "live")
        XCTAssertEqual(store.threadActivityByKey[thread.id], .working)
        store.handleAppServerNotification(provider: .codex, method: "turn/completed",
            params: ["threadId": "t", "turn": ["id": "live", "status": "interrupted"]])
        XCTAssertNotEqual(store.threadActivityByKey[thread.id], .working)
    }
}
