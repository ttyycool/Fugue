import XCTest
@testable import FugueDeck

final class DeckPromptDeliveryTests: XCTestCase {
    func testPromptDeliveryHelpers() {
        XCTAssertGreaterThan(DeckPromptDelivery.submitDelay, 0.12, "past Codex/TRAE's 120 ms paste window")
        XCTAssertEqual(DeckPromptDelivery.split("hello\r").body, "hello")
        XCTAssertTrue(DeckPromptDelivery.split("hello\r").submit)
        XCTAssertFalse(DeckPromptDelivery.split("\u{1b}").submit)
        XCTAssertEqual(
            DeckPromptDelivery.threadID(ofRollout: "/Users/me/.trae/cli/sessions/2026/12/07/rollout-2026-12-07T16-23-19-01a24f99-a4ab-73a2-acf3-6df55cf29827.jsonl"),
            "01a24f99-a4ab-73a2-acf3-6df55cf29827"
        )
        XCTAssertNil(DeckPromptDelivery.threadID(ofRollout: "/tmp/notes.jsonl"))
        XCTAssertEqual(
            DeckPromptDelivery.queueArguments(
                target: .init(executable: "/bin/traex", threadID: "01a24f99-a4ab-73a2-acf3-6df55cf29827"),
                text: "-v is a flag"
            ),
            ["/bin/traex", "queue", "--thread", "01a24f99-a4ab-73a2-acf3-6df55cf29827", "--message=-v is a flag"]
        )
        XCTAssertTrue(DeckPromptDelivery.canQueue("fix the build"))
        XCTAssertFalse(DeckPromptDelivery.canQueue("/model"))
        XCTAssertFalse(DeckPromptDelivery.canQueue("!ls"))
        XCTAssertFalse(DeckPromptDelivery.canQueue("  "))
    }

    /// The queue is the one of the folder the TUI keeps its account and conversations in, which may
    /// be its own: with Deck's, the message would be handed to another account.
    func testAPromptIsQueuedInTheFolderOfTheAgentItIsFor() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("deck-queue-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (codex, record) = (dir.appendingPathComponent("codex"), dir.appendingPathComponent("queued"))
        try "#!/bin/sh\necho \"${CODEX_HOME-unset} $HOME $4\" > '\(record.path)'\necho 'Queued message'\n".write(to: codex, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: codex.path)
        setenv("CODEX_HOME", "/decks/own", 1)
        defer { unsetenv("CODEX_HOME") }
        for (environment, dataDir, queued) in [
            (["HOME": "/Users/u", "CODEX_HOME": "/work/codex"], nil, "/work/codex /Users/u"),
            (["HOME": "/Users/u"], "/ignored", "unset /Users/u"),
            (nil, "/work/codex", "/work/codex \(NSHomeDirectory())")
        ] as [([String: String]?, String?, String)] {
            let folder = try XCTUnwrap(DeckPromptDelivery.queueFolder(agent: "codex", environment: environment, dataDir: dataDir))
            try DeckPromptDelivery.runQueue(target: .init(executable: codex.path, threadID: "t-1", folder: folder), text: "for this account only")
            XCTAssertEqual(try String(contentsOf: record, encoding: .utf8), queued + " --message=for this account only\n")
        }
        XCTAssertNil(DeckPromptDelivery.queueFolder(agent: "codex", environment: nil, dataDir: nil), "typed instead")
        XCTAssertEqual(DeckPromptDelivery.queueFolder(agent: "traex", environment: ["TRAE_HOME": "/t"], dataDir: nil), ["TRAECLI_HOME": nil, "TRAE_HOME": "/t", "HOME": nil])
    }
}
