import Foundation
import FugueCodingAgents
import XCTest
@testable import Fugue

final class AgentQuestionLineTests: XCTestCase {
    /// A question an agent's screen shows is never cut away as chrome.
    func testQuestionLinesOfEveryAgentAreRecognised() {
        let lines = [
            "│ Question 1 of 2 │",
            "│   › [ ] FugueDeck │",
            "→ Answer questions (Enter to select/next, Esc to skip)",
            "Enter to select · ↑/↓ to navigate · Esc to cancel",
            "  4. [ ] Type something else",
            "Question 1/2 (2 unanswered)",
            "Question 1/2: 想要哪种风格？",
            "  3. None of the above",
            "Optionally, add details in notes (tab) · Enter to submit",
        ]
        for line in lines {
            XCTAssertTrue(AgentScreenCleaner.isInteractivePromptLine(trimmed: line.trimmingCharacters(in: .whitespaces)), line)
        }
        XCTAssertFalse(AgentScreenCleaner.isInteractivePromptLine(trimmed: "The question is settled."))
    }
}
