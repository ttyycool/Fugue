import Foundation

/// Claude Code's side chat (`/btw`) as its terminal screen shows it since 2.1.354: a pane at the
/// right, from the screen's top down to the rule above the conversation's input box, with an
/// input of its own:
///
///      the conversation          │                                  ✕
///                                │ ❯ a question
///                                │
///                                │ ⏺ its answer
///                                │
///                                │───────────────────────────────────
///                                │ ❯ Ask a side question ⏎
///                                │───────────────────────────────────
///                                │   esc to go back · ctrl+x c to copy
///     ────────────────────────────────────────────────────────────────
///     ❯ the conversation's input
///     ────────────────────────────────────────────────────────────────
///
/// It takes the keys when it opens: a prompt typed then is asked in the side chat instead of the
/// conversation. Answers are not read from here but from the session's log (`DeckSideChat`).
/// Older versions show a panel in the input box's place (`DeckClaudeSidePanel`).
/// Same rules as the server's `claude_side_chat.rs`.
struct DeckClaudeSideChatPane: Equatable {
    /// The latest question, when it shows: while the pane answers, not the one of an earlier
    /// exchange it was scrolled up to.
    var question: String?
    var answering: Bool
    /// The pane says that the question got no answer.
    var unanswered: Bool
    /// The keys go to the pane.
    var focused: Bool
    /// Esc gives the keys back to the conversation. Not while the pane answers: it stops the
    /// answer then.
    var escLeaves: Bool

    static func parse(vt: String) -> DeckClaudeSideChatPane? {
        parsed.value(for: vt) { parse(screen: DeckVTScreen(vt: vt)) }
    }

    private static let parsed = DeckRecentResults<DeckClaudeSideChatPane?>()

    static func parse(screen: DeckVTScreen) -> DeckClaudeSideChatPane? {
        func character(_ row: Int, _ column: Int) -> Character? { screen.cell(row: row, column: column)?.character }
        // The divider: a column of │ from the first row on, whose row ends with the ✕.
        let first = 0..<screen.columnCount(row: 0)
        guard let last = first.last(where: { !(character(0, $0) ?? " ").isWhitespace }), character(0, last) == "✕",
              let divider = first.last(where: { character(0, $0) == "│" }) else { return nil }
        var height = 0
        while character(height, divider) == "│" { height += 1 }
        func text(_ row: Int, before end: Int) -> String {
            var text = ""
            for column in (divider + 1)..<max(divider + 1, min(end, screen.columnCount(row: row))) {
                guard let cell = screen.cell(row: row, column: column) else { text.append(" "); continue }
                if !cell.isContinuation { text.append(cell.character == "\u{00A0}" ? " " : cell.character) }
            }
            while text.last == " " { text.removeLast() }
            return text
        }
        let rows = (0..<height).map { text($0, before: .max) }
        func isRule(_ text: String) -> Bool { text.count >= 10 && text.allSatisfy { $0 == "─" } }
        func opens(_ text: String) -> Bool { text.trimmingCharacters(in: .whitespaces).hasPrefix("❯") }
        // Its input box: ❯ between two rules.
        guard let bottom = rows.lastIndex(where: isRule),
              let top = rows[..<bottom].lastIndex(where: isRule), opens(rows[top + 1]) else { return nil }

        var question: String?
        // The exchanges, up to the ✕'s column: a pane with more than it can show has its scroll
        // bar there (↑ │ ↓), on blank rows too.
        var after = (1..<max(1, top)).map { text($0, before: last) }[...]
        if let start = after.lastIndex(where: opens) {
            let end = after[start...].firstIndex { $0.isEmpty } ?? after.endIndex
            var asked = after[start..<end].map { $0.trimmingCharacters(in: .whitespaces) }
            asked[0] = asked[0].dropFirst().trimmingCharacters(in: .whitespaces)
            // Compared without its spaces (`DeckSideQuestion.sameQuestion`).
            question = asked.joined(separator: " ")
            after = after[end...]
        }
        let footer = rows[(bottom + 1)...].joined(separator: " ")
        let stops = footer.contains("esc to stop")
        let escLeaves = footer.contains("esc to go back")
        let cursorInside = screen.cursor.map { $0.row < height && $0.column > divider } ?? false
        let answering = stops || after.contains { $0.hasSuffix("Answering…") || $0.hasSuffix("Waiting…") }
        // " ↑ 83 more · ↓ 30 more"
        let moreBelow = after.last { !$0.isEmpty }.map { $0.contains("↓ ") && $0.hasSuffix(" more") } ?? false
        return DeckClaudeSideChatPane(
            question: question?.isEmpty == true || (answering && moreBelow) ? nil : question,
            answering: answering,
            unanswered: after.contains { $0.contains("No answer yet") || $0.contains("No answer. Ask again") },
            focused: !footer.contains("to type here") && (cursorInside || stops || escLeaves),
            escLeaves: escLeaves
        )
    }
}
