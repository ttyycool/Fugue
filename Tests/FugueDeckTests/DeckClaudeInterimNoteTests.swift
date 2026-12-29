import XCTest
@testable import FugueDeck

/// Claude Code records the model's notes between tool calls ("The server is four days old; next
/// I read its lookup.") as `thinking` blocks ending in a blank line, and the reasoning itself as
/// empty ones (seen in 2.1.309-2.1.340 logs). Deck shows a note as its own paragraph, like any
/// remark before tool calls, not as a thought folded into the calls.
final class DeckClaudeInterimNoteTests: XCTestCase {
    func testANoteBetweenToolCallsIsCommentaryAndAThoughtStaysAThought() throws {
        XCTAssertTrue(DeckLocalTrackAReader.isClaudeInterimNote("Tests pass; next I build.\n\n"))
        XCTAssertFalse(DeckLocalTrackAReader.isClaudeInterimNote(""))
        XCTAssertFalse(DeckLocalTrackAReader.isClaudeInterimNote("reasoning without the blank line"))
        XCTAssertFalse(DeckLocalTrackAReader.isClaudeInterimNote(String(repeating: "x", count: 2100) + "\n\n"))

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("deck-notes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("session.jsonl")
        let lines = [
            #"{"type":"user","uuid":"u1","message":{"role":"user","content":"why is it broken?"}}"#,
            #"{"type":"assistant","uuid":"a1","parentUuid":"u1","message":{"id":"m1","role":"assistant","content":[{"type":"thinking","thinking":"","signature":"s"}]}}"#,
            #"{"type":"assistant","uuid":"a2","parentUuid":"a1","message":{"id":"m1","role":"assistant","content":[{"type":"thinking","thinking":"The server is four days old; next I read its lookup.\n\n","signature":"s"}]}}"#,
            #"{"type":"assistant","uuid":"a3","parentUuid":"a2","message":{"id":"m1","role":"assistant","content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"ls"}}]}}"#,
            #"{"type":"user","uuid":"r1","parentUuid":"a3","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"ok"}]}}"#,
            #"{"type":"assistant","uuid":"a4","parentUuid":"r1","message":{"id":"m2","role":"assistant","content":[{"type":"thinking","thinking":"a real thought","signature":"s"}]}}"#,
            #"{"type":"assistant","uuid":"a5","parentUuid":"a4","message":{"id":"m3","role":"assistant","content":[{"type":"text","text":"Found it."}]}}"#,
        ]
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)

        let turns = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeTranscript(at: url))
        let steps = turns.filter { $0.kind == .assistant }.flatMap(\.resolvedSteps)
        let note = steps.first { $0.text == "The server is four days old; next I read its lookup." }
        XCTAssertEqual(note?.kind, .commentary, "the note before the call is its own paragraph: \(steps.map { "\($0.kind)" })")
        XCTAssertEqual(steps.first { $0.text == "a real thought" }?.kind, .thinking)
        XCTAssertEqual(steps.last?.text, "Found it.")
    }
}
