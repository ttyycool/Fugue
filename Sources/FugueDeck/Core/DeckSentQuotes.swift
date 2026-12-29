import Foundation

/// The label of a quote card, in the composer and in a sent prompt's bubble: who wrote the
/// passage and, when it is not from the receiving agent's own conversation, where it is from.
public func deckQuoteCardHeading(author: String, isExcerpt: Bool, origin: DeckQuoteOrigin) -> String {
    let what = isExcerpt ? "引用 \(author) 的片段" : "引用 \(author) 的消息"
    switch origin {
    case .sameConversation:
        return what
    case .earlierAgent(let agent):
        return "\(what) · 切换前与 \(agent.isEmpty ? "上一个 agent" : agent) 的对话"
    case .otherThread(let title, _):
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty ? "\(what) · 来自另一个会话" : "\(what) · 来自「\(clean)」"
    }
}

/// A quote read back out of a prompt Deck sent (`formatDeckPromptWithQuotes`).
public struct DeckSentQuote: Equatable, Sendable {
    public let text: String
    /// The agent's name, or 你 for the user's own message.
    public let author: String
    public let isExcerpt: Bool
    /// Where the passage came from, seen from the conversation the prompt was sent to.
    public let origin: DeckQuoteOrigin

    public var isFromUser: Bool { author == "你" }

    /// The same label the composer's card had.
    public var cardHeading: String {
        deckQuoteCardHeading(author: author, isExcerpt: isExcerpt, origin: origin)
    }
}

/// A prompt Deck sent with quotes ahead of it, read back: the quotes, and what the user wrote.
///
/// Only Deck's own serialization is read: each quote a Markdown block quote whose first line is
/// one of `deckQuoteHeading`'s headings ("> Quoting Claude Code's reply:", "> Quoting part of my
/// earlier message:", with or without where it is from), the quotes and the message apart by a
/// blank line. The Chinese headings Deck wrote before 2026-12-19 ("> 引用 Claude Code 的回复：",
/// "> 引用我之前的消息中的一段：") are read the same way, as conversations on disk still hold them.
/// An ordinary block quote the user typed has no such heading and stays text.
public struct DeckSentPrompt: Equatable, Sendable {
    public let quotes: [DeckSentQuote]
    /// What the user wrote after the quotes (empty when the prompt was only images).
    public let text: String

    /// nil when `text` does not begin with a quote Deck wrote.
    public static func parse(_ text: String) -> DeckSentPrompt? {
        let start = text.drop { $0 == " " || $0 == "\n" || $0 == "\r" || $0 == "\t" }
        guard start.hasPrefix("> Quoting ") || start.hasPrefix("> 引用") else { return nil }
        let lines = String(start).replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var index = 0
        var quotes: [DeckSentQuote] = []
        while index < lines.count, lines[index].hasPrefix("> "),
              let heading = Heading(String(lines[index].dropFirst(2))) {
            index += 1
            var body: [String] = []
            while index < lines.count, lines[index].hasPrefix(">") {
                let line = lines[index]
                body.append(line.hasPrefix("> ") ? String(line.dropFirst(2)) : String(line.dropFirst()))
                index += 1
            }
            let quoted = body.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            // Deck never sends an empty quote.
            guard !quoted.isEmpty else { return nil }
            quotes.append(DeckSentQuote(text: quoted, author: heading.author, isExcerpt: heading.isExcerpt, origin: heading.origin))
            guard index < lines.count else { break }
            // A blank line after each quote; anything else is not Deck's.
            guard lines[index].trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            index += 1
        }
        guard !quotes.isEmpty else { return nil }
        let rest = index < lines.count ? lines[index...].joined(separator: "\n") : ""
        return DeckSentPrompt(quotes: quotes, text: rest.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Who wrote an earlier agent's passage when its name is not known.
    static let previousAgent = "the previous agent"

    /// A quote's heading line, without its "> ".
    private struct Heading {
        let author: String
        let isExcerpt: Bool
        let origin: DeckQuoteOrigin

        init?(_ line: String) {
            let from: String?
            let legacy: Bool
            if let g = DeckSentPrompt.groups(DeckSentPrompt.headingPattern, line) {
                author = g[2] != nil ? "你" : (g[3] ?? "")
                isExcerpt = g[1] != nil
                (from, legacy) = (g[4], false)
            } else if let g = DeckSentPrompt.groups(DeckSentPrompt.legacyHeadingPattern, line) {
                author = g[1] != nil ? "你" : (g[2] ?? "")
                isExcerpt = g[3] != nil
                (from, legacy) = (g[4], true)
            } else {
                return nil
            }
            guard let from else {
                origin = .sameConversation
                return
            }
            guard let origin = legacy ? DeckSentPrompt.legacyOrigin(from) : DeckSentPrompt.origin(from) else { return nil }
            self.origin = origin
        }
    }

    /// The groups of `pattern`'s match of the whole of `text` (nil for one that did not take
    /// part); nil when it does not match.
    private static func groups(_ pattern: NSRegularExpression, _ text: String) -> [String?]? {
        let ns = text as NSString
        guard let match = pattern.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return (0..<match.numberOfRanges).map { i in
            let r = match.range(at: i)
            return r.location == NSNotFound ? nil : ns.substring(with: r)
        }
    }

    /// What is inside "(from …)".
    private static func origin(_ from: String) -> DeckQuoteOrigin? {
        if let g = groups(earlierAgentPattern, from) {
            let who = g[1] ?? ""
            return .earlierAgent(who == previousAgent ? "" : who)
        }
        if let g = groups(otherThreadPattern, from) {
            return .otherThread(title: g[1] ?? "", agentName: g[2] ?? "")
        }
        return nil
    }

    /// What is inside "（出自…）" in a heading from before 2026-12-19.
    private static func legacyOrigin(_ from: String) -> DeckQuoteOrigin? {
        if let g = groups(legacyEarlierAgentPattern, from) {
            let who = g[1] ?? ""
            return .earlierAgent(who == "上一个 agent" ? "" : who)
        }
        if let g = groups(legacyOtherThreadPattern, from) {
            return .otherThread(title: g[1] ?? "", agentName: g[2] ?? "")
        }
        return nil
    }

    // `deckQuoteHeading`: Quoting, part of, whose (my earlier message / X's reply), (from …), :
    private static let headingPattern = try! NSRegularExpression(
        pattern: #"^Quoting (part of )?(?:(my earlier message)|(.+?)'s reply)(?: \(from (.+)\))?:$"#
    )
    private static let earlierAgentPattern = try! NSRegularExpression(
        pattern: #"^this conversation with (.+), before the agent was switched$"#
    )
    private static let otherThreadPattern = try! NSRegularExpression(
        pattern: #"^another conversation(?: “(.*)”)?(?: with (.+))?$"#
    )

    // The Chinese headings before 2026-12-19: whose (引用我之前的消息 / 引用 X 的回复), 中的一段,
    // (出自…), ：
    private static let legacyHeadingPattern = try! NSRegularExpression(
        pattern: #"^引用(?:(我之前的消息)| (.*?) 的回复)(中的一段)?(?:（出自(.+)）)?：$"#
    )
    private static let legacyEarlierAgentPattern = try! NSRegularExpression(
        pattern: #"^本会话切换 agent 之前与 (.*) 的对话$"#
    )
    private static let legacyOtherThreadPattern = try! NSRegularExpression(
        pattern: #"^另一个会话(?:「(.*)」)?(?:中与 (.*) 的对话)?$"#
    )
}
