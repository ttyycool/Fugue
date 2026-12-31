import Foundation
import XCTest
@testable import FugueDeck
import FugueTestDefaults

/// "Seen" lives in fugue-server: a reply shown on any client (a Fugue tab on screen, the mobile
/// page, Deck) clears the unread mark everywhere. Deck follows it and reports it.
final class DeckSeenStateTests: XCTestCase {
    private func status(_ state: Int, seen: Bool?) -> DeckProgramStatus {
        DeckProgramStatus(id: "", state: state, kind: 0, progress: -1, app: "claude", message: "", title: "", updated_at_ms: 1, seen: seen)
    }

    private func block(_ statuses: [String: DeckProgramStatus]) -> DeckBlockSnapshot {
        DeckBlockSnapshot(
            block_id: "block:b", window_id: "window:w", session_id: "session:s", title: "", label: nil,
            program_name: "claude", cwd: "/tmp", cols: 80, rows: 24, pid: 1, foreground_group: 1,
            starting: false, exited: nil, output_seq: 0, statuses: statuses
        )
    }

    func testOnlyDoneBlockedAndErrorReportsCountAndAnOlderServerSaysNothing() {
        XCTAssertNil(block([:]).attentionReportsSeen)
        XCTAssertNil(block(["": status(1, seen: false)]).attentionReportsSeen, "working carries no mark")
        XCTAssertNil(block(["": status(2, seen: nil)]).attentionReportsSeen, "a server without `seen`")
        XCTAssertEqual(block(["": status(2, seen: false)]).attentionReportsSeen, false)
        XCTAssertEqual(block(["": status(2, seen: true), "job": status(1, seen: false)]).attentionReportsSeen, true)
        XCTAssertEqual(block(["": status(2, seen: true), "b": status(4, seen: false)]).attentionReportsSeen, false)
    }

    func testFugueStatusRecordsCarrySeen() {
        XCTAssertEqual(DeckProgramStatus.parse(id: "", record: ["state": "done", "seen": true]).seen, true)
        XCTAssertNil(DeckProgramStatus.parse(id: "", record: ["state": "done"]).seen)
    }

    /// Read in Fugue (its tab on screen), the reply's mark clears in Deck's sidebar; a reply no
    /// client has shown is marked even when Deck did not see the turn finish.
    @MainActor
    func testSidebarMarkFollowsWhatAnyClientHasSeen() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let sessionID = "session:5eed0000-0000-0000-0000-000000000001"
        func seed(seen: Bool) {
            server.replaceSessions([.init(
                id: sessionID, label: "Work",
                windows: [
                    .init(id: "window:w-shown", label: "Shown", blockID: "block:b-shown", programName: "claude", title: "Claude Code", cwd: "/tmp", statusState: "working"),
                    .init(id: "window:w-done", label: "Done", blockID: "block:b-done", programName: "claude", title: "Claude Code", cwd: "/tmp", statusState: "done", statusSeen: seen),
                ],
                captureText: ""
            )])
        }
        seed(seen: false)

        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { store.shutdownAllTransports() }
        let local = DeckHostConfig.localMac.id
        await store.connectHost(id: local)
        store.selectThread(hostID: local, sessionID: sessionID, windowID: "window:w-shown")
        let doneKey = DeckStore.threadKey(hostID: local, sessionID: sessionID, windowID: "window:w-done")
        await store.refreshHostState(id: local)
        XCTAssertTrue(store.unreadCompletedThreads.contains(doneKey), "no client has shown the reply")
        XCTAssertTrue(store.hasUnseenReports, "the eye carries the dot")

        seed(seen: true)
        await store.refreshHostState(id: local)
        XCTAssertFalse(store.unreadCompletedThreads.contains(doneKey), "shown in Fugue: read here too")
        XCTAssertFalse(store.hasUnseenReports)
        store.unreadCompletedThreads.insert(DeckStore.threadKey(hostID: local, sessionID: sessionID, windowID: "window:closed"))
        XCTAssertFalse(store.hasUnseenReports, "a mark left by a closed tab does not light the eye")
    }

    /// The reference app marks a Blocked report made out of view: an app-server agent asking for approval or
    /// for an answer while its tab is not on screen is unseen until the tab is shown.
    @MainActor
    func testAQuestionAskedOffScreenIsUnseenUntilShown() {
        let store = DeckStore(autoStart: false, localControlDirectory: NSTemporaryDirectory() + "deck-unseen-\(UUID().uuidString)")
        let key = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "thr-1")
        store.handleAppServerRequest(provider: .codex, id: .string("req-1"), method: "item/commandExecution/requestApproval",
                                     params: ["threadId": "thr-1", "turnId": "t", "itemId": "c", "command": "ls"])
        XCTAssertEqual(store.threadActivityByKey[key], .waiting_for_user)
        XCTAssertTrue(store.unreadCompletedThreads.contains(key), "asked out of view")
        store.selectAppServerThread(provider: .codex, threadID: "thr-1")
        XCTAssertFalse(store.unreadCompletedThreads.contains(key), "shown: seen")
        store.handleAppServerRequest(provider: .codex, id: .string("req-2"), method: "item/commandExecution/requestApproval",
                                     params: ["threadId": "thr-1", "turnId": "t", "itemId": "c2", "command": "ls"])
        XCTAssertFalse(store.unreadCompletedThreads.contains(key), "asked on screen: nothing to mark")
    }

    /// Deck reports a reply it shows to the server that runs the terminal, and reads `seen` back
    /// from it, against a real fugue-server.
    func testDeckMarksAReplySeenOnTheServerForEveryClient() async throws {
        let serverBin = TestServerBinary.url(.debug).path
        guard FileManager.default.isExecutableFile(atPath: serverBin) else {
            throw XCTSkip("build server/ first (cargo build -p fugue-server)")
        }
        let dir = "/tmp/fg-dseen-\(UUID().uuidString.prefix(6))"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let port = 40_000 + Int.random(in: 0..<20_000)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: serverBin)
        proc.arguments = ["--state-dir", dir, "--http-bind", "127.0.0.1:\(port)", "--auth-token", "tok", "--relay", "none"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        defer { proc.terminate() }

        let host = DeckHostConfig(id: "r", name: "test", isLocal: false, url: "http://127.0.0.1:\(port)", token: "tok")
        let client = DeckServerClient(host: host)
        var connected = false
        for _ in 0..<50 where !connected {
            do { try await client.connect(); connected = true } catch { try await Task.sleep(nanoseconds: 100_000_000) }
        }
        XCTAssertTrue(connected)
        defer { client.disconnect() }

        let created = try await client.rpcRaw(method: "session.create", params: ["cwd": dir, "command": ["/bin/sh"]])
        let session = try JSONSerialization.jsonObject(with: created) as? [String: Any]
        let windows = session?["windows"] as? [[String: Any]]
        let blockID = try XCTUnwrap((windows?.first?["blocks"] as? [[String: Any]])?.first?["block_id"] as? String)
        try await client.writeBlock(blockID: blockID, text: "printf '\\033]7501;state=done:id=agent:app=test\\007'\n")

        func agentBlock() async throws -> DeckBlockSnapshot? {
            let state = try await client.fetchState()
            return state.sessions.flatMap(\.windows).flatMap(\.blocks).first { $0.block_id == blockID }
        }
        var blk: DeckBlockSnapshot?
        for _ in 0..<50 {
            blk = try await agentBlock()
            if blk?.statuses["agent"]?.state == 2 { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertEqual(blk?.statuses["agent"]?.seen, false)
        XCTAssertEqual(blk?.attentionReportsSeen, false)

        try await client.markBlockSeen(blockID: blockID)
        blk = try await agentBlock()
        XCTAssertEqual(blk?.statuses["agent"]?.seen, true)
        XCTAssertEqual(blk?.attentionReportsSeen, true)
    }
}
