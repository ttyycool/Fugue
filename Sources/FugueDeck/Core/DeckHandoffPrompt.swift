import Foundation

/// The prompt a conversation is handed to another agent with (`DeckStore.buildHandoffPrompt`):
/// a header naming the agent and conversation it comes from, the last turns as a summary, then
/// the user's request under "[Current request]". The agent reads all of it; Deck shows the request
/// alone, since the summary repeats what the conversation above it already shows (user report
/// 2026-12-13: the bubble was the whole handoff).
///
/// The prompt is English whatever the UI language (user decision 2026-12-19), in this format,
/// which the Web Shell page (`handoffPrompt` in clients/fugue-web/palette.js) writes too:
///
///     [Context handoff from <agent>: <title>]        ": <title>" left out when there is none
///     Previous agent: <agent> · Conversation ID: <id> · Full log: <path>
///     Below is a summary of the last few turns. If you need more context, read the conversation identified above.
///     User: …
///     Assistant: …
///
///     [Current request]
///     <the user's request>
///
/// The two lines after the header come only with an id or a log, each part only when known.
/// Before 2026-12-19 the prompt was Chinese ("[上下文交接 · 来自 <agent>「<title>」]" …
/// "[当前请求]"); conversations on disk still hold such prompts, so `request(in:)` reads both.
enum DeckHandoffPrompt {
    static let headerPrefix = "[Context handoff from "
    static let requestMark = "[Current request]"

    /// The Chinese header and mark Deck wrote before 2026-12-19, read back only.
    static let legacyHeaderPrefix = "[上下文交接 · 来自 "
    static let legacyRequestMark = "[当前请求]"

    /// The header line: the agent, then the conversation's title when it has one.
    static func header(sourceAgent: String, sourceTitle: String) -> String {
        let title = sourceTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? "\(headerPrefix)\(sourceAgent)]" : "\(headerPrefix)\(sourceAgent): \(title)]"
    }

    /// The line naming the conversation it comes from; nil with neither an id nor a log.
    static func originLine(sourceAgent: String, conversationID: String?, logPath: String?) -> String? {
        var parts: [String] = []
        if let id = conversationID?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty {
            parts.append("Conversation ID: \(id)")
        }
        if let path = logPath?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty {
            parts.append("Full log: \(path)")
        }
        guard !parts.isEmpty else { return nil }
        return (["Previous agent: \(sourceAgent)"] + parts).joined(separator: " · ")
    }

    static let summaryNote = "Below is a summary of the last few turns. If you need more context, read the conversation identified above."

    /// The user's request in a prompt sent with a handoff; nil for any other text.
    static func request(in text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let mark: String
        if trimmed.hasPrefix(headerPrefix) {
            mark = requestMark
        } else if trimmed.hasPrefix(legacyHeaderPrefix) {
            mark = legacyRequestMark
        } else {
            return nil
        }
        // The last mark: a summarised turn may quote an earlier handoff, mark included.
        guard let at = trimmed.range(of: "\n" + mark, options: .backwards) else { return nil }
        let request = trimmed[at.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        return request.isEmpty ? nil : request
    }

    /// `turn` as the conversation shows it: a handoff prompt as its request.
    static func shown(_ turn: DeckTranscriptTurn) -> DeckTranscriptTurn {
        guard turn.kind == .user, let request = request(in: turn.text) else { return turn }
        var shown = turn
        shown.text = request
        return shown
    }

    /// The conversation's id as its agent's log names it: Claude Code's `<id>.jsonl`, Codex's
    /// `rollout-<time>-<id>.jsonl`, Antigravity's `brain/<id>/…`. The last UUID in the path;
    /// nil when it has none.
    static func conversationID(logPath: String) -> String? {
        let pattern = "[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let whole = NSRange(logPath.startIndex..., in: logPath)
        guard let last = regex.matches(in: logPath, range: whole).last, let range = Range(last.range, in: logPath) else { return nil }
        return String(logPath[range])
    }
}
