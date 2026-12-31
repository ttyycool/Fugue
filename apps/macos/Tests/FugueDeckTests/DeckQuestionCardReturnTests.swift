import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// Return in a question card's own-answer field sends the answer, like the card's button.
final class DeckQuestionCardReturnTests: XCTestCase {
    static let ownAnswer = "或者输入自己的回答…"
    static let customReply = "或者输入自定义回复…"

    static func question(_ text: String) -> DeckClaudePendingQuestion.Question {
        .init(question: text, header: "", options: [.init(label: "Postgres", description: ""), .init(label: "SQLite", description: "")])
    }

    @MainActor
    func testReturnInTheOwnAnswerFieldSubmitsWhatWasTyped() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        var submitted: [DeckClaudeQuestionAnswer] = []
        let asked = DeckClaudePendingQuestion(tool_use_id: "toolu_return_1", questions: [Self.question("Which database?")])
        let card = DeckClaudeQuestionCard(question: asked, palette: .light) { submitted.append($0) }
        let window = OffscreenClicker(card.frame(width: 700).padding(20), size: NSSize(width: 740, height: 420))
        defer { window.close() }

        XCTAssertTrue(window.pressReturn(inField: Self.ownAnswer))
        XCTAssertTrue(submitted.isEmpty, "Return with nothing chosen or typed sends nothing")

        XCTAssertTrue(window.type("DuckDB", inField: Self.ownAnswer))
        XCTAssertTrue(submitted.isEmpty, "typing alone sends nothing")
        XCTAssertTrue(window.pressReturn(inField: Self.ownAnswer))
        XCTAssertEqual(submitted, [DeckClaudeQuestionAnswer(selected: [[]], custom: ["DuckDB"])])
    }

    /// With several questions Return sends the card only when each has an answer.
    @MainActor
    func testReturnWaitsUntilEveryQuestionHasAnAnswer() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        var submitted: [DeckClaudeQuestionAnswer] = []
        let asked = DeckClaudePendingQuestion(tool_use_id: "toolu_return_2", questions: [Self.question("Which database?"), Self.question("Which cache?")])
        let card = DeckClaudeQuestionCard(question: asked, palette: .light) { submitted.append($0) }
        let window = OffscreenClicker(card.frame(width: 700).padding(20), size: NSSize(width: 740, height: 520))
        defer { window.close() }

        XCTAssertTrue(window.type("DuckDB", inField: Self.ownAnswer, at: 0))
        XCTAssertTrue(window.pressReturn(inField: Self.ownAnswer, at: 0))
        XCTAssertTrue(submitted.isEmpty, "the second question has no answer yet")

        XCTAssertTrue(window.type("Redis", inField: Self.ownAnswer, at: 1))
        XCTAssertTrue(window.pressReturn(inField: Self.ownAnswer, at: 1))
        XCTAssertEqual(submitted, [DeckClaudeQuestionAnswer(selected: [[], []], custom: ["DuckDB", "Redis"])])
    }

    /// The card for an app-server's question (`item/tool/requestUserInput`): Return sends what
    /// was typed, and nothing from an empty field.
    @MainActor
    func testReturnInAnAppServerQuestionsFieldSubmitsWhatWasTyped() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        var submitted: [[String: [String]]] = []
        let request = DeckAppServerUserInputRequest(
            rawRequestID: .int(7), provider: .codex, threadID: "t", turnID: "u", itemID: "i",
            questions: [.init(id: "db", header: "", question: "Which database?", options: [.init(label: "Postgres"), .init(label: "SQLite")], isOther: true)]
        )
        let card = DeckUserInputCard(request: request, palette: .light) { submitted.append($0) }
        let window = OffscreenClicker(card.frame(width: 700).padding(20), size: NSSize(width: 740, height: 420))
        defer { window.close() }

        XCTAssertTrue(window.pressReturn(inField: Self.customReply))
        XCTAssertTrue(submitted.isEmpty, "Return in an empty field is not an answer")

        XCTAssertTrue(window.type("DuckDB", inField: Self.customReply))
        XCTAssertTrue(window.pressReturn(inField: Self.customReply))
        XCTAssertEqual(submitted, [["db": ["DuckDB"]]])
    }
}

extension OffscreenClicker {
    /// The fields with this placeholder, top one first.
    private func fields(placeholder: String) -> [NSTextField] {
        var found: [NSTextField] = []
        func walk(_ v: NSView) {
            if let field = v as? NSTextField, field.placeholderString == placeholder { found.append(field) }
            v.subviews.forEach(walk)
        }
        walk(hosting)
        return found.sorted { $0.convert($0.bounds, to: nil).midY > $1.convert($1.bounds, to: nil).midY }
    }

    /// The editor of the `index`-th field with this placeholder, the field focused first.
    private func editor(placeholder: String, at index: Int) -> NSTextView? {
        let all = fields(placeholder: placeholder)
        guard all.indices.contains(index) else { return nil }
        if all[index].currentEditor() == nil { window.makeFirstResponder(all[index]) }
        settle(0.1)
        return all[index].currentEditor() as? NSTextView
    }

    /// Types `text` at the end of the field, through its editor like a user's keys.
    func type(_ text: String, inField placeholder: String, at index: Int = 0) -> Bool {
        guard let editor = editor(placeholder: placeholder, at: index) else { return false }
        editor.insertText(text, replacementRange: NSRange(location: (editor.string as NSString).length, length: 0))
        settle(0.15)
        return true
    }

    /// Return in the field: the command its editor gets for the key.
    func pressReturn(inField placeholder: String, at index: Int = 0) -> Bool {
        guard let editor = editor(placeholder: placeholder, at: index) else { return false }
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        settle(0.15)
        return true
    }
}
