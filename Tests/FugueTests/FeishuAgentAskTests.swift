import Foundation
import FugueCodingAgents
import XCTest
@testable import Fugue

final class FeishuAgentAskTests: XCTestCase {
    func testCodexRolloutExtractorDetectsPendingRequestUserInputAndClearsOnOutputOrTurnComplete() throws {
        let adapter = CodexAgentAdapter(agent: .codex)
        let argsJSON = #"{"questions":[{"id":"db","header":"Storage","question":"Choose storage","options":[{"label":"SQLite","description":"Local file"},{"label":"Postgres","description":"Server"}]},{"id":"notes","question":"Any extra constraints?","options":null}]}"#

        let rawSteps: [[String: Any]] = [
            ["type": "event_msg", "payload": ["type": "user_message", "message": "Design storage"]],
            [
                "type": "response_item",
                "payload": [
                    "type": "function_call",
                    "call_id": "call_codex_1",
                    "name": "request_user_input",
                    "arguments": argsJSON,
                ],
            ],
        ]
        let reducedPending = rawSteps.compactMap { adapter.reduceStep($0) }
        let pendingSummary = try XCTUnwrap(adapter.summarizeLatestTurn(reducedPending, fileAgeSeconds: 1.0))
        let pending = try XCTUnwrap(pendingSummary.pendingUserInput)
        XCTAssertEqual(pending.callID, "call_codex_1")
        XCTAssertEqual(pending.argumentsJSON, argsJSON)

        // Matching function_call_output clears pendingUserInput.
        let answeredSteps = rawSteps + [[
            "type": "response_item",
            "payload": [
                "type": "function_call_output",
                "call_id": "call_codex_1",
                "output": "very large output dropped by reduceStep",
            ],
        ]]
        let reducedAnswered = answeredSteps.compactMap { adapter.reduceStep($0) }
        let answeredSummary = try XCTUnwrap(adapter.summarizeLatestTurn(reducedAnswered, fileAgeSeconds: 1.0))
        XCTAssertNil(answeredSummary.pendingUserInput)

        // task_complete also clears pendingUserInput.
        let completedSteps = rawSteps + [[
            "type": "event_msg",
            "payload": ["type": "task_complete"],
        ]]
        let reducedCompleted = completedSteps.compactMap { adapter.reduceStep($0) }
        let completedSummary = try XCTUnwrap(adapter.summarizeLatestTurn(reducedCompleted, fileAgeSeconds: 1.0))
        XCTAssertNil(completedSummary.pendingUserInput)
    }
}
