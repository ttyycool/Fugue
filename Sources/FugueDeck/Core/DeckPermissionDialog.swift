import Foundation

/// A question with its choices at the bottom of an agent's screen: may it run this command, make
/// this edit, reach this host; which way to go on. Read by its shape, for every agent (the twin of
/// fugue-server's `screen::permission`):
///
///       Would you like to run the following command?        ← the question
///
///       Reason: the sandbox has no network                  ← what it is about
///
///       $ make fetch
///
///     › 1. Yes, proceed (y)                                 ← its choices, one highlighted
///       2. Yes, and don't ask again for these files (a)
///       3. No, and tell Codex what to do differently (esc)
///
///       Press enter to confirm or esc to cancel
///
/// Claude Code puts what it is about between a rule and the question; Cursor writes the command
/// above it, the reason below, and no numbers. A list the user opened (`/model`, `/permissions`)
/// has the same hint row and asks nothing: it is not one.
struct DeckPermissionDialog: Equatable, Sendable {
    var question: String?
    /// What the question is about, as on screen without its blank rows: the command, the reason,
    /// the files.
    var about: [String]
    /// Whether the question comes before what it is about (Codex, TRAE).
    var questionFirst: Bool
    var options: [String]
    var highlighted: Int
    /// Whether it asks for a yes or a no, not for one of several ways.
    var asksPermission: Bool
    /// The row of the screen it starts at.
    var firstLine: Int

    /// All it says, in the order of the screen.
    var message: String {
        let question = question.map { [$0] } ?? []
        return (questionFirst ? question + about : about + question).joined(separator: "\n")
    }

    /// How much of the screen is read (the server reads as much).
    private static let screenRows = 44
    /// How far above its choices a dialog is read (a patch or a plan can be long).
    private static let bodyRows = 40
    /// The rows shown of what it is about: the first ones, a mark, the last ones.
    private static let aboutRows = 14
    private static let aboutHead = 8

    private static let markers: Set<Character> = ["❯", "›", ">", "▶", "▸", "→"]
    private static let questions = [
        "do you want", "would you like", "do you trust", "allow ", "approve ", "grant ", "are you sure", "implement this plan",
        // Cursor
        "run this", "delete this", "write to this", "read this", "proceed with this",
    ]
    private static let acceptWords: Set<String> = [
        "yes", "allow", "approve", "accept", "run", "proceed", "continue", "grant", "trust", "enable", "delete", "fetch",
    ]
    private static let declineWords: Set<String> = [
        "no", "deny", "reject", "decline", "skip", "cancel", "don't", "abort", "disable", "stay",
    ]

    /// Whether choosing `label` refuses what is asked.
    static func declines(_ label: String) -> Bool { declineWords.contains(firstWord(label)) }
    /// Whether choosing `label` allows what is asked.
    static func accepts(_ label: String) -> Bool { acceptWords.contains(firstWord(label)) }

    private static func firstWord(_ label: String) -> String {
        String(label.prefix { $0.isLetter || $0 == "'" || $0 == "’" }).lowercased().replacingOccurrences(of: "’", with: "'")
    }

    /// `label` without the key it names at its end: "Yes, proceed (y)" → "Yes, proceed"; nil when
    /// it names none.
    static func withoutKey(_ label: String) -> String? {
        guard label.hasSuffix(")"), let open = label.lastIndex(of: "(") else { return nil }
        let keys = label[label.index(after: open)...].dropLast().components(separatedBy: " or ")
        guard keys.allSatisfy({ $0 == "esc" || $0 == "enter" || $0 == "tab" || $0 == "shift+tab" || $0.count == 1 }) else { return nil }
        return label[..<open].trimmingCharacters(in: .whitespaces)
    }

    /// The dialog that ends `plain`, if one is up.
    static func read(_ plain: String) -> DeckPermissionDialog? {
        read(screen: plain.split(separator: "\n", omittingEmptySubsequences: false).map(String.init))
    }

    /// As `read`, for a screen already in rows.
    static func read(screen: [String]) -> DeckPermissionDialog? {
        let all = screen[..<((screen.lastIndex { !trim($0).isEmpty } ?? -1) + 1)]
        let start = max(0, all.count - screenRows)
        // Cursor draws a box around some.
        let rows = all[start...].map { row -> String in
            let open = row.contains(where: { $0 == "│" || $0 == "┃" }) ? String(row.map { $0 == "│" || $0 == "┃" ? " " : $0 }) : row
            return trimmedEnd(open)
        }
        guard var dialog = read(rows: rows) else { return nil }
        dialog.firstLine += start
        return dialog
    }

    private static func read(rows: [String]) -> DeckPermissionDialog? {
        // Nothing but a few hints under it: no input box, no conversation.
        func ends(_ choices: Choices) -> Bool {
            let below = rows[choices.end...].filter { !$0.isEmpty }
            return below.count <= 4 && !below.contains {
                isRule($0) || (markers.contains(trim($0).first ?? " ") && !$0.contains("Waiting for decision"))
            }
        }
        let numbered = numberedChoices(rows).flatMap { ends($0) ? $0 : nil }
        guard let choices = numbered ?? plainChoices(rows).flatMap({ ends($0) ? $0 : nil }) else { return nil }
        let asksPermission = choices.labels.contains(where: accepts) && choices.labels.contains(where: declines)
        guard choices.numbered || asksPermission else { return nil }
        // A question with an answer to write (AskUserQuestion, request_user_input) has its own card.
        let hints = rows[choices.end...].joined(separator: " ").lowercased()
        let labels = choices.labels.map { $0.lowercased() }
        if labels.contains(where: { label in ["type something", "chat about this", "none of the above", "["].contains { label.hasPrefix($0) } })
            || ["submit answer", "add notes", "enter to select", "enter next/submit", "type to search"].contains(where: hints.contains) {
            return nil
        }

        let floor = max(0, choices.first - bodyRows)
        let rule = (floor..<choices.first).last { isRule(rows[$0]) && trim(rows[$0]).count >= 8 }
        let top = rule.map { $0 + 1 } ?? floor
        if rows[top..<choices.first].contains(where: {
            let line = trim($0).lowercased()
            return (line.hasPrefix("question ") && line.contains("/")) || line.contains("☐") || line.contains("☒")
        }) {
            return nil
        }
        // The paragraph right above the choices.
        let nearEnd = (top..<choices.first).last { !rows[$0].isEmpty }.map { $0 + 1 } ?? top
        var near = nearEnd
        while near > top, !rows[near - 1].isEmpty, !isConversation(rows[near - 1]) { near -= 1 }

        // The question: the nearest row that starts one and ends, wrapped or not, with "?"; else
        // the paragraph right above, when it is one.
        var question: Range<Int>?
        if asksPermission {
            for from in (top..<nearEnd).reversed() where question == nil {
                let low = trim(rows[from]).lowercased()
                if low.contains("needs your approval") { question = from..<(from + 1); break }
                guard questions.contains(where: low.hasPrefix) else { continue }
                for end in (from + 1)...max(from + 1, min(from + 3, nearEnd)) {
                    if rows[end - 1].isEmpty { break }
                    if rows[end - 1].hasSuffix("?") { question = from..<end; break }
                }
            }
        }
        if question == nil, choices.numbered, near < nearEnd, rows[nearEnd - 1].hasSuffix("?"),
           let from = (near..<nearEnd).last(where: { $0 == near || [".", "?", ":", "!"].contains(rows[$0 - 1].last) }) {
            question = from..<nearEnd
        }

        func above(_ to: Int) -> Range<Int> { (rule != nil ? top : paragraphAbove(rows, top: top, from: to))..<to }
        var before: Range<Int>, after: Range<Int>
        if let question {
            after = question.upperBound..<choices.first
            // Codex, TRAE: what it is about follows the question. Claude Code: it is above. Cursor:
            // the command above, the reason below.
            let explained = rows[after].contains { !$0.isEmpty }
            before = explained && choices.numbered ? question.lowerBound..<question.lowerBound : above(question.lowerBound)
        } else if asksPermission, !choices.numbered {
            before = above(near)
            after = near..<choices.first
        } else if asksPermission, rule != nil {
            before = top..<choices.first
            after = top..<top
        } else {
            // Several things to pick from and nothing asked: a list the user opened.
            return nil
        }
        let body = about(Array(rows[before]) + Array(rows[after]))
        let text = question.map { rows[$0].map(trim).joined(separator: " ") }
        // agy's tool menu has a reader of its own, which knows all its choices.
        if text == DeckAgentInterstitial.toolPermissionHeading, body.last?.hasPrefix("tool:") == true { return nil }
        return DeckPermissionDialog(
            question: text,
            about: body,
            questionFirst: question != nil && before.isEmpty,
            options: choices.labels,
            highlighted: choices.highlighted,
            asksPermission: asksPermission,
            firstLine: before.isEmpty ? (question?.lowerBound ?? after.lowerBound) : before.lowerBound
        )
    }

    // MARK: - Choices

    private struct Choice {
        var number: Int?
        var label: String
        var marked: Bool
        /// Where its label starts: a wrapped label goes on there.
        var column: Int
    }

    private struct Choices {
        var first: Int
        /// The row after the last one.
        var end: Int
        var labels: [String]
        var highlighted: Int
        var numbered: Bool
    }

    /// "❯ 2. Yes, and …", "  3. No", "❯ Run (once) (y)".
    private static func choice(_ row: String) -> Choice? {
        var column = indent(row)
        var text = Substring(trim(row))
        let marked = markers.contains(text.first ?? " ")
        if marked {
            let rest = text.dropFirst()
            guard rest.first == " " else { return nil }
            column += 1 + rest.prefix { $0.isWhitespace }.count
            text = rest.drop { $0.isWhitespace }
        }
        let digits = text.prefix { $0.isASCII && $0.isNumber }
        var number: Int?
        let tail = text.dropFirst(digits.count)
        if (1...2).contains(digits.count), tail.first == "." || tail.first == ")", tail.dropFirst().first == " " {
            number = Int(digits)
            let rest = tail.dropFirst()
            column += digits.count + 1 + rest.prefix { $0.isWhitespace }.count
            text = rest.drop { $0.isWhitespace }
        }
        guard !text.isEmpty, marked || number != nil else { return nil }
        return Choice(number: number, label: String(text), marked: marked, column: column)
    }

    /// The numbered choices that end with the last numbered row.
    private static func numberedChoices(_ rows: [String]) -> Choices? {
        guard let last = rows.lastIndex(where: { choice($0)?.number != nil }) else { return nil }
        // Upwards from the last to number 1; rows between them are wrapped labels.
        var found: [(row: Int, choice: Choice)] = []
        var wrapped: [Int] = []
        var index = last
        while true {
            if var item = choice(rows[index]), let number = item.number {
                if let next = found.first?.choice.number, number + 1 != next { return nil }
                for row in wrapped.reversed() {
                    guard indent(rows[row]) >= item.column else { return nil }
                    item.label += " " + trim(rows[row])
                }
                wrapped = []
                found.insert((index, item), at: 0)
                if number == 1 { break }
            } else if isRule(rows[index]) || wrapped.count >= 4 {
                return nil
            } else if !rows[index].isEmpty {
                wrapped.append(index)
            }
            guard index > 0 else { return nil }
            index -= 1
        }
        guard (2...9).contains(found.count) else { return nil }
        var end = last + 1
        while end < rows.count, !rows[end].isEmpty, indent(rows[end]) >= found[found.count - 1].choice.column, !isRule(rows[end]) {
            found[found.count - 1].choice.label += " " + trim(rows[end])
            end += 1
        }
        // One is highlighted; without that it is a numbered list in an answer.
        let marked = found.indices.filter { found[$0].choice.marked }
        guard marked.count == 1 else { return nil }
        return Choices(first: found[0].row, end: end, labels: found.map(\.choice.label), highlighted: marked[0], numbered: true)
    }

    /// Choices without numbers (Cursor): the highlighted row and those above and below it that
    /// start where its label does. One of them names its key: a prompt being written is no dialog.
    private static func plainChoices(_ rows: [String]) -> Choices? {
        guard let at = rows.lastIndex(where: { row in choice(row).map { $0.marked && $0.number == nil } ?? false }),
              let marked = choice(rows[at]) else { return nil }
        func same(_ row: Int) -> Bool { !rows[row].isEmpty && indent(rows[row]) == marked.column }
        var first = at
        while first > 0, same(first - 1) { first -= 1 }
        var end = at + 1
        while end < rows.count, same(end) { end += 1 }
        guard (2...9).contains(end - first) else { return nil }
        let labels = (first..<end).map { $0 == at ? marked.label : trim(rows[$0]) }
        guard labels.contains(where: { withoutKey($0) != nil }) else { return nil }
        return Choices(first: first, end: end, labels: labels, highlighted: at - first, numbered: false)
    }

    // MARK: - Rows

    /// The rows of what a dialog is about: no blank rows and separators, the common indent gone,
    /// the middle of a long one left out.
    private static func about(_ rows: [String]) -> [String] {
        let rows = rows.filter { row in !row.isEmpty && !trim(row).allSatisfy { "╌┄-─━═".contains($0) } }
        let common = rows.map(indent).min() ?? 0
        var out = rows.map { String($0.dropFirst(common).prefix(400)) }
        if out.count > aboutRows {
            out = Array(out.prefix(aboutHead)) + ["…"] + Array(out.suffix(aboutRows - aboutHead - 1))
        }
        return out
    }

    /// Where the paragraph above row `from` starts (`from` when it is conversation, or none). A
    /// host's transcript carries its screen without blank rows: there the conversation's last
    /// marked row ends it.
    private static func paragraphAbove(_ rows: [String], top: Int, from: Int) -> Int {
        let stripped = !rows.contains("")
        var end = from
        while end > top, rows[end - 1].isEmpty { end -= 1 }
        var start = end
        while start > top, !rows[start - 1].isEmpty {
            if stripped, isConversation(rows[start - 1]) || end - start >= 8 { break }
            start -= 1
        }
        if start == end || end - start > 8 || isConversation(rows[start]) { return from }
        return start
    }

    /// A line of the conversation, or of the agent's own status, above a dialog.
    private static func isConversation(_ row: String) -> Bool {
        guard let first = trim(row).first else { return false }
        if markers.contains(first) || "•●⏺○✻✳■⎿└".contains(first) { return true }
        return first.unicodeScalars.first.map { (0x2800...0x28FF).contains($0.value) } ?? false
    }

    private static func isRule(_ row: String) -> Bool {
        let text = trim(row)
        return !text.isEmpty && text.allSatisfy { "─━═-_▔▁".contains($0) }
    }

    private static func indent(_ row: String) -> Int { row.prefix { $0.isWhitespace }.count }
    private static func trim(_ row: String) -> String { row.trimmingCharacters(in: .whitespaces) }
    private static func trimmedEnd(_ row: String) -> String {
        guard let last = row.lastIndex(where: { !$0.isWhitespace }) else { return "" }
        return String(row[...last])
    }
}
