import Foundation

/// Which agent's terminal Q&A picker produced a `CursorPendingQuestion`.
public enum AgentQuestionPickerKind: String, Equatable, Sendable {
    case cursor
    case claude
    case codex
    case traex
    case agy

    public var displayName: String {
        switch self {
        case .cursor: return "Cursor"
        case .claude: return "Claude Code"
        case .codex: return "Codex"
        case .traex: return "TRAE"
        case .agy: return "Antigravity"
        }
    }
}

/// A live interactive Q&A form shown by Cursor CLI (`AskQuestion`), Claude Code (`AskUserQuestion`),
/// Codex / TRAE (`request_user_input`), or Antigravity (`ask_question`) in a terminal.
public struct CursorPendingQuestion: Equatable, Sendable {
    public struct Option: Equatable, Sendable {
        public var label: String
        public var isSelected: Bool
        public var isHighlighted: Bool

        public init(label: String, isSelected: Bool = false, isHighlighted: Bool = false) {
            self.label = label
            self.isSelected = isSelected
            self.isHighlighted = isHighlighted
        }
    }

    /// Stable identifier across refreshes for the current question.
    public var id: String
    public var title: String
    /// 0-based active question index (`Question 1 of 2` -> `0`).
    public var questionIndex: Int
    public var totalQuestions: Int
    public var prompt: String
    public var allowMultiple: Bool
    /// Non-freeform options in display order (the picker's built-in custom/other row sits at index `options.count`).
    public var options: [Option]
    /// 0-based index of the row currently highlighted, or `options.count` when on the custom row.
    public var highlightedIndex: Int
    public var otherSelected: Bool
    public var otherText: String
    /// Which terminal picker owns this question (defaults to `.cursor`).
    public var pickerKind: AgentQuestionPickerKind

    public init(
        id: String,
        title: String,
        questionIndex: Int,
        totalQuestions: Int,
        prompt: String,
        allowMultiple: Bool,
        options: [Option],
        highlightedIndex: Int,
        otherSelected: Bool = false,
        otherText: String = "",
        pickerKind: AgentQuestionPickerKind = .cursor
    ) {
        self.id = id
        self.title = title
        self.questionIndex = questionIndex
        self.totalQuestions = totalQuestions
        self.prompt = prompt
        self.allowMultiple = allowMultiple
        self.options = options
        self.highlightedIndex = highlightedIndex
        self.otherSelected = otherSelected
        self.otherText = otherText
        self.pickerKind = pickerKind
    }

    /// Compact signature capturing question identity and option state for Feishu card diffing.
    public var signature: String {
        let optSig = options.map { "\($0.isSelected ? "1" : "0"):\($0.label)" }.joined(separator: "|")
        return "\(pickerKind.rawValue)#\(id)#\(allowMultiple ? "m" : "s")#\(highlightedIndex)#\(optSig)"
    }
}

/// One terminal input step to drive Cursor CLI's `ask-question-form.tsx` picker.
public enum CursorPickerAction: Equatable, Sendable {
    /// `"up"`, `"down"`, `"left"`, `"right"`, `"space"`, `"enter"`, or `"escape"`.
    case key(String)
    /// Freeform text typed while focused on Cursor's `"Other:"` row.
    case text(String)
}

/// Parsed intent of a plain-text reply (e.g. from a Feishu thread) while Cursor shows `AskQuestion`.
public enum CursorQuestionTextReply: Equatable, Sendable {
    case skip
    /// 0-based option indices in ascending order.
    case pick([Int])
    /// Freeform answer to type into Cursor's `"Other:"` row.
    case custom(String)
}

public enum CursorAskQuestionParser: Sendable {
    private static let ansiEscapeRegex: NSRegularExpression = compileStaticRegex(
        #"\u{001B}(?:\[[0-9;?]*[ -/]*[@-~]|\][^\u{0007}\u{001B}]*(?:\u{0007}|\u{001B}\\)|[@-Z\\-_])"#
    )
    private static let questionOfRegex: NSRegularExpression = compileStaticRegex(
        #"^Question\s+([1-9][0-9]*)\s+of\s+([1-9][0-9]*)$"#,
        options: [.caseInsensitive]
    )
    private static let promptHeaderRegex: NSRegularExpression = compileStaticRegex(
        #"^([1-9][0-9]*)\.\s+(.+)$"#
    )
    private static let checkboxOptionRegex: NSRegularExpression = compileStaticRegex(
        #"^(?:(›|>|❯)\s*)?\[(x|X| )\]\s*(.*)$"#
    )

    public static func stripANSI(_ raw: String) -> String {
        guard raw.contains("\u{1B}") else { return raw }
        let ns = raw as NSString
        return ansiEscapeRegex.stringByReplacingMatches(
            in: raw,
            range: NSRange(location: 0, length: ns.length),
            withTemplate: ""
        )
    }

    /// Cursor's `interaction-utils.ts` (`Q7`): strips a trailing model-supplied `"Other"` /
    /// `"Something else"` option because the TUI always appends its own freeform `"Other"` row.
    public static func isTrailingOtherLabel(_ label: String) -> Bool {
        let lower = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower == "other"
            || lower == "something else"
            || lower.hasPrefix("other:")
            || lower.hasPrefix("other -")
            || lower.hasPrefix("other (")
            || lower.hasPrefix("something else:")
            || lower.hasPrefix("something else -")
            || lower.hasPrefix("something else (")
    }

    public static func strippingTrailingOtherOption<T>(_ options: [T], label: (T) -> String) -> [T] {
        guard let last = options.last, isTrailingOtherLabel(label(last)) else { return options }
        return Array(options.dropLast())
    }

    /// True when the terminal screen currently shows Cursor CLI's live `AskQuestion` form.
    public static func isAskQuestionScreen(_ rawScreen: String) -> Bool {
        parseScreen(rawScreen) != nil
    }

    /// Parses Cursor CLI's live `ask-question-form.tsx` box from a plain or ANSI terminal capture.
    public static func parseScreen(_ rawScreen: String) -> CursorPendingQuestion? {
        let plain = stripANSI(rawScreen)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let allLines = plain.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let window = Array(allLines.suffix(70))
        guard !window.isEmpty else { return nil }

        // Locate the active AskQuestion chrome near the bottom of the screen.
        var footerIndex: Int?
        var composerHintIndex: Int?
        for idx in stride(from: window.count - 1, through: 0, by: -1) {
            let lower = stripBoxBorders(window[idx]).lowercased()
            if composerHintIndex == nil, lower.contains("answer questions (enter to select/next") {
                composerHintIndex = idx
            }
            if footerIndex == nil,
               (lower.contains("↑/↓ option") && (lower.contains("space select") || lower.contains("enter next/submit")))
                || (lower.contains("enter next/submit") && lower.contains("esc to skip")) {
                footerIndex = idx
                break
            }
        }
        guard let anchorIndex = footerIndex ?? composerHintIndex else { return nil }

        // Ensure no normal idle composer (`→ Plan, search, build anything` / `→ Add a follow-up`) sits below the form.
        if let fIdx = footerIndex, fIdx + 1 < window.count {
            for below in window[(fIdx + 1)...] {
                let t = below.trimmingCharacters(in: .whitespaces)
                let lower = t.lowercased()
                if lower.contains("answer questions (enter to select/next") { continue }
                if (t.hasPrefix("→ ") || t.hasPrefix("> ")),
                   (lower.contains("add a follow-up") || lower.contains("plan, search, build anything")) {
                    return nil
                }
            }
        }

        // Find the nearest `"Question X of Y"` above the anchor.
        var qMetaIndex: Int?
        var questionNumber = 1
        var totalQuestions = 1
        let searchFloor = max(0, anchorIndex - 45)
        for idx in stride(from: anchorIndex - 1, through: searchFloor, by: -1) {
            let inner = stripBoxBorders(window[idx])
            let ns = inner as NSString
            if let m = questionOfRegex.firstMatch(in: inner, range: NSRange(location: 0, length: ns.length)),
               m.numberOfRanges >= 3,
               let qNum = Int(ns.substring(with: m.range(at: 1))),
               let qTot = Int(ns.substring(with: m.range(at: 2))),
               qNum >= 1, qTot >= qNum {
                qMetaIndex = idx
                questionNumber = qNum
                totalQuestions = qTot
                break
            }
        }
        guard let qIndexLine = qMetaIndex else { return nil }

        // Title sits right above `"Question X of Y"` inside the same box.
        var title = "Clarifying Questions"
        for idx in stride(from: qIndexLine - 1, through: max(0, qIndexLine - 5), by: -1) {
            let raw = window[idx].trimmingCharacters(in: .whitespaces)
            if isHorizontalBoxRule(raw) { break }
            let inner = stripBoxBorders(raw)
            if !inner.isEmpty {
                title = inner
                break
            }
        }

        // Parse prompt + options between `qIndexLine + 1` and `anchorIndex - 1`.
        var promptParts: [String] = []
        var options: [CursorPendingQuestion.Option] = []
        var highlightedIndex: Int?
        var otherSelected = false
        var otherText = ""
        var sawOther = false
        var inOptions = false
        var inOther = false

        for idx in (qIndexLine + 1)..<anchorIndex {
            let rawLine = window[idx]
            let trimmedRaw = rawLine.trimmingCharacters(in: .whitespaces)
            if isHorizontalBoxRule(trimmedRaw) { break }
            let inner = stripBoxBorders(rawLine)
            if inner.isEmpty { continue }

            let nsInner = inner as NSString
            if let m = checkboxOptionRegex.firstMatch(in: inner, range: NSRange(location: 0, length: nsInner.length)) {
                inOptions = true
                let hasCursor = m.range(at: 1).location != NSNotFound
                let mark = nsInner.substring(with: m.range(at: 2)).lowercased()
                let isSelected = (mark == "x")
                let body = nsInner.substring(with: m.range(at: 3)).trimmingCharacters(in: .whitespaces)

                if isOtherOptionText(body) {
                    sawOther = true
                    inOther = true
                    otherSelected = isSelected
                    otherText = extractOtherTypedText(from: body)
                    if hasCursor {
                        highlightedIndex = options.count
                    }
                } else {
                    inOther = false
                    if hasCursor {
                        highlightedIndex = options.count
                    }
                    options.append(
                        CursorPendingQuestion.Option(
                            label: body,
                            isSelected: isSelected,
                            isHighlighted: hasCursor
                        )
                    )
                }
                continue
            }

            if !inOptions {
                if promptParts.isEmpty,
                   let m = promptHeaderRegex.firstMatch(in: inner, range: NSRange(location: 0, length: nsInner.length)),
                   m.numberOfRanges >= 3 {
                    promptParts.append(nsInner.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespaces))
                } else {
                    promptParts.append(inner)
                }
            } else if inOther {
                let extra = extractOtherTypedText(from: inner)
                if !extra.isEmpty {
                    otherText = otherText.isEmpty ? extra : "\(otherText) \(extra)"
                }
            } else if !options.isEmpty {
                // Wrapped continuation line for the current option label.
                let lastIdx = options.count - 1
                let sep = shouldJoinWithoutSpace(options[lastIdx].label, inner) ? "" : " "
                options[lastIdx].label += sep + inner
            }
        }

        var prompt = promptParts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        var allowMultiple = false
        if prompt.hasSuffix("(multi-select)") {
            allowMultiple = true
            prompt = String(prompt.dropLast("(multi-select)".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !prompt.isEmpty, (!options.isEmpty || sawOther) else { return nil }

        let resolvedHighlighted = min(highlightedIndex ?? 0, options.count)
        let key = squeezed(prompt).prefix(28)
        let id = "cursor-screen:\(questionNumber):\(totalQuestions):\(key)"
        return CursorPendingQuestion(
            id: id,
            title: title,
            questionIndex: questionNumber - 1,
            totalQuestions: totalQuestions,
            prompt: prompt,
            allowMultiple: allowMultiple,
            options: options,
            highlightedIndex: resolvedHighlighted,
            otherSelected: otherSelected,
            otherText: otherText
        )
    }

    /// Exact keystroke sequence for Cursor CLI's `ask-question-form.tsx` (`5086.index.js`), starting
    /// from `highlightedIndex` on the currently displayed question.
    public static func keyActions(
        selectedIndices: [Int],
        customText: String?,
        optionCount: Int,
        allowMultiple: Bool,
        highlightedIndex: Int = 0,
        skip: Bool = false
    ) -> [CursorPickerAction] {
        if skip { return [.key("escape")] }

        let cleanedCustom: String? = customText.flatMap { raw in
            let oneLine = raw.split(whereSeparator: \.isNewline).joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return oneLine.isEmpty ? nil : oneLine
        }
        let picked = Array(Set(selectedIndices.filter { $0 >= 0 && $0 < optionCount })).sorted()
        guard cleanedCustom != nil || !picked.isEmpty else { return [] }

        var actions: [CursorPickerAction] = []
        var cursor = max(0, min(highlightedIndex, optionCount))

        func move(to target: Int) {
            let clamped = max(0, min(target, optionCount))
            if clamped > cursor {
                for _ in 0..<(clamped - cursor) { actions.append(.key("down")) }
            } else if clamped < cursor {
                for _ in 0..<(cursor - clamped) { actions.append(.key("up")) }
            }
            cursor = clamped
        }

        if allowMultiple {
            if let text = cleanedCustom {
                for opt in picked {
                    move(to: opt)
                    actions.append(.key("space"))
                }
                move(to: optionCount) // Built-in "Other:" row
                actions.append(.text(text))
                actions.append(.key("enter"))
            } else if let last = picked.last {
                for opt in picked.dropLast() {
                    move(to: opt)
                    actions.append(.key("space"))
                }
                // In Cursor's multi-select handler, Enter runs `k(..., "select")` (idempotent add)
                // and advances to the next question or submits on the final question.
                move(to: last)
                actions.append(.key("enter"))
            }
        } else {
            if let text = cleanedCustom {
                move(to: optionCount)
                actions.append(.text(text))
                actions.append(.key("enter"))
            } else if let choice = picked.first {
                move(to: choice)
                actions.append(.key("enter"))
            }
        }
        return actions
    }

    /// Interprets a plain-text reply from Feishu while Cursor shows `question`.
    public static func parseTextReply(_ raw: String, for question: CursorPendingQuestion) -> CursorQuestionTextReply {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower == "skip" || lower == "跳过" || lower == "/esc" || lower == "esc" || lower == "取消" {
            return .skip
        }
        if !question.options.isEmpty {
            // Single option index ("1", "2") or multi-select list ("1,3", "1 3", "1、2").
            let separators = CharacterSet(charactersIn: ",，、;； \t")
            let tokens = trimmed.components(separatedBy: separators).filter { !$0.isEmpty }
            if !tokens.isEmpty, (tokens.count == 1 || question.allowMultiple) {
                let parsed = tokens.compactMap { Int($0) }
                if parsed.count == tokens.count,
                   parsed.allSatisfy({ $0 >= 1 && $0 <= question.options.count }) {
                    return .pick(Array(Set(parsed.map { $0 - 1 })).sorted())
                }
            }
        }
        return .custom(trimmed)
    }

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

    private static func isHorizontalBoxRule(_ trimmed: String) -> Bool {
        guard trimmed.count >= 4 else { return false }
        return trimmed.unicodeScalars.allSatisfy { scalar in
            scalar == "─" || scalar == "━" || scalar == "═"
                || scalar == "╭" || scalar == "╮" || scalar == "╰" || scalar == "╯"
                || scalar == "┌" || scalar == "┐" || scalar == "└" || scalar == "┘"
                || scalar == "├" || scalar == "┤" || scalar == "┬" || scalar == "┴"
                || scalar == "-" || CharacterSet.whitespaces.contains(scalar)
        }
    }

    private static func isOtherOptionText(_ body: String) -> Bool {
        let lower = body.lowercased()
        return lower == "other" || lower.hasPrefix("other:")
    }

    private static func extractOtherTypedText(from body: String) -> String {
        var text = body
        if text.lowercased().hasPrefix("other:") {
            text = String(text.dropFirst("other:".count)).trimmingCharacters(in: .whitespaces)
        }
        if text.lowercased() == "(type to answer)" || text.lowercased() == "type to answer)" {
            return ""
        }
        return text
    }

    private static func shouldJoinWithoutSpace(_ lhs: String, _ rhs: String) -> Bool {
        guard let last = lhs.unicodeScalars.last, let first = rhs.unicodeScalars.first else { return false }
        let isCJK: (UnicodeScalar) -> Bool = { s in
            (0x4E00...0x9FFF).contains(s.value)
                || (0x3000...0x303F).contains(s.value)
                || (0xFF00...0xFFEF).contains(s.value)
        }
        return isCJK(last) || isCJK(first)
    }

    private static func squeezed(_ text: String) -> String {
        String(text.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }.map(Character.init))
    }
}
