import Foundation
import XCTest
@testable import FugueDeck

/// The time beside "思考中" counts the whole answer: what the agent puts out on the way, a question
/// or an approval does not start it again, only the next answer does.
@MainActor
final class DeckThinkingClockTests: XCTestCase {
    private func date(_ ms: Int64) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }

    func testTheClockStartsWhereTheServerSaysTheAnswerBegan() {
        let store = DeckStore(autoStart: false)
        store.workingSinceByThread["t"] = date(1_700_000_090_000)
        store.serverActivityByKey["t"] = DeckServerActivity(rev: 3, phase: .working, since_ms: 1_700_000_090_000,
                                                            answering_since_ms: 1_700_000_000_000)
        XCTAssertEqual(store.answeringSince(threadKey: "t"), date(1_700_000_000_000), "an approval came between")
        store.serverActivityByKey["t"] = DeckServerActivity(rev: 4, phase: .working, since_ms: 1_700_000_090_000)
        XCTAssertEqual(store.answeringSince(threadKey: "t"), date(1_700_000_090_000), "a server older than the field")
        XCTAssertNil(store.answeringSince(threadKey: "other"))
    }

    func testTheActivityReadsTheFieldAndDoesWithoutIt() throws {
        let with = try XCTUnwrap(DeckServerActivity.parse(["phase": "working", "since_ms": 5, "answering_since_ms": 2, "rev": 1]))
        XCTAssertEqual(with.answering_since_ms, 2)
        XCTAssertNil(try XCTUnwrap(DeckServerActivity.parse(["phase": "working", "since_ms": 5, "rev": 1])).answeringSince)
    }

    func testAnAppServerThreadsItemsDoNotMoveTheClockAndTheNextTurnDoes() throws {
        let store = DeckStore(autoStart: false)
        let thread = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "t")
        store.selectedAppServerThreadKey = thread
        func notify(_ method: String, _ turn: String, _ params: [String: Any]) {
            store.handleAppServerNotification(provider: .codex, method: method, params: params.merging(["threadId": "t", "turnId": turn]) { x, _ in x })
        }
        notify("turn/started", "a", ["turn": ["id": "a", "status": "inProgress"]])
        let first = try XCTUnwrap(store.answeringSince(threadKey: thread))
        Thread.sleep(forTimeInterval: 0.02)
        notify("item/started", "a", ["item": ["id": "c", "type": "commandExecution", "command": "make"]])
        notify("item/completed", "a", ["item": ["id": "c", "type": "commandExecution", "command": "make", "exitCode": 0]])
        XCTAssertEqual(store.answeringSince(threadKey: thread), first)
        notify("turn/completed", "a", ["turn": ["id": "a", "status": "completed"]])
        XCTAssertNil(store.answeringSince(threadKey: thread))
        notify("turn/started", "b", ["turn": ["id": "b", "status": "inProgress"]])
        XCTAssertGreaterThan(try XCTUnwrap(store.answeringSince(threadKey: thread)), first)
    }
}
