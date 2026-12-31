import Foundation

public enum CursorAskQuestionParser: Sendable {
    private static let questionOfRegex: NSRegularExpression = compileStaticRegex(
        #"^Question\s+([1-9][0-9]*)\s+of\s+([1-9][0-9]*)$"#,
        options: [.caseInsensitive]
    )
    private static let checkboxOptionRegex: NSRegularExpression = compileStaticRegex(
        #"^(?:(›|>|❯)\s*)?\[(x|X| )\]\s*(.*)$"#
    )

    /// True if `line` belongs to Cursor CLI's live `AskQuestion` form chrome or options.
    public static func isCursorQuestionLine(_ trimmedLine: String) -> Bool {
        let inner = stripBoxBorders(trimmedLine)
        let lower = inner.lowercased()
        if lower.contains("answer questions (enter to select/next") { return true }
        if lower.contains("↑/↓ option") && (lower.contains("space select") || lower.contains("enter next/submit")) {
            return true
        }
        let ns = inner as NSString
        if questionOfRegex.firstMatch(in: inner, range: NSRange(location: 0, length: ns.length)) != nil {
            return true
        }
        if checkboxOptionRegex.firstMatch(in: inner, range: NSRange(location: 0, length: ns.length)) != nil {
            return true
        }
        return false
    }

    // MARK: - Helpers

    private static func stripBoxBorders(_ line: String) -> String {
        var s = line.trimmingCharacters(in: .whitespaces)
        while let first = s.first, first == "│" || first == "┃" || first == "║" {
            s.removeFirst()
            s = s.trimmingCharacters(in: .whitespaces)
        }
        while let last = s.last, last == "│" || last == "┃" || last == "║" {
            s.removeLast()
            s = s.trimmingCharacters(in: .whitespaces)
        }
        return s
    }
}
