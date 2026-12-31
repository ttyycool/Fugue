import Foundation

/// Unified interactive Q&A screen parser & picker key driver for ALL Fugue-supported coding agents:
/// - Cursor CLI (`AskQuestion` / `ask-question-form.tsx`)
/// - Claude Code (`AskUserQuestion` / `Enter to select · Esc to cancel` + `Type something.`)
/// - Codex & TRAE (`request_user_input` / `Question X/Y` + `None of the above` / `以上都不是`)
/// - Antigravity (`agy` `ask_question` / `Question X/Y: <prompt>`)
public enum AgentInteractiveQuestionParser: Sendable {
    private static let codexQuestionHeaderRegex: NSRegularExpression = compileStaticRegex(
        #"^Question\s+([1-9][0-9]*)/([1-9][0-9]*)(?:\s*\((.+)\))?\s*:?\s*(.*)$"#,
        options: [.caseInsensitive]
    )

    /// True if `trimmedLine` belongs to any agent's live interactive Q&A picker chrome.
    public static func isAgentQuestionLine(_ trimmedLine: String) -> Bool {
        if CursorAskQuestionParser.isCursorQuestionLine(trimmedLine) { return true }
        let lower = trimmedLine.lowercased()
        if lower.contains("esc to cancel"), lower.contains("enter to select") || lower.contains("space to toggle") { return true }
        if lower.contains("type something.") || lower.contains("type something else") || lower.contains("chat about this") { return true }
        if lower.contains("none of the above") || lower.contains("optionally, add details in notes") { return true }
        if lower.contains("以上都不是") || lower.contains("submit with unanswered") { return true }
        let ns = trimmedLine as NSString
        if codexQuestionHeaderRegex.firstMatch(in: trimmedLine, range: NSRange(location: 0, length: ns.length)) != nil {
            return true
        }
        return false
    }
}
