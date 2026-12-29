import Foundation

/// Unified interactive Q&A screen parser & picker key driver for ALL Fugue-supported coding agents:
/// - Cursor CLI (`AskQuestion` / `ask-question-form.tsx`)
/// - Claude Code (`AskUserQuestion` / `Enter to select · Esc to cancel` + `Type something.`)
/// - Codex & TRAE (`request_user_input` / `Question X/Y` + `None of the above` / `以上都不是`)
/// - Antigravity (`agy` `ask_question` / `Question X/Y: <prompt>`)
public enum AgentInteractiveQuestionParser: Sendable {
    private static let numberedOptRegex: NSRegularExpression = compileStaticRegex(
        #"^(?:(❯|›|>|▶)\s*)?([1-9][0-9]*)[\.\)]\s*(?:(☐|☑|☒|\[[ xX✔✓]\])\s*)?(.+)$"#
    )
    private static let codexQuestionHeaderRegex: NSRegularExpression = compileStaticRegex(
        #"^Question\s+([1-9][0-9]*)/([1-9][0-9]*)(?:\s*\((.+)\))?\s*:?\s*(.*)$"#,
        options: [.caseInsensitive]
    )

    /// Detects a live interactive Q&A picker from any supported coding agent on the terminal screen.
    public static func parseScreen(_ rawScreen: String, agentHint: CodingAgent? = nil) -> CursorPendingQuestion? {
        if let cursorQ = CursorAskQuestionParser.parseScreen(rawScreen) {
            return cursorQ
        }
        let plain = CursorAskQuestionParser.stripANSI(rawScreen)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = Array(plain.split(separator: "\n", omittingEmptySubsequences: false).map(String.init).suffix(70))
        guard !lines.isEmpty else { return nil }

        if let claudeQ = parseClaudeScreen(lines) {
            return claudeQ
        }
        if let codexQ = parseCodexOrTraeScreen(lines, agentHint: agentHint) {
            return codexQ
        }
        if let agyQ = parseAntigravityScreen(lines) {
            return agyQ
        }
        return nil
    }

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

    // MARK: - Claude Code (`AskUserQuestion`)

    private static func parseClaudeScreen(_ lines: [String]) -> CursorPendingQuestion? {
        // Claude's picker ends with a hint line with `Esc to cancel` and `Enter to select`, or
        // (a multi-select question, Claude Code 2.1.340) `Space to toggle`, or `Enter to confirm`
        // while the cursor is on the own-answer row; its options end with `Type something.`
        // (`Type something else` in 2.1.340).
        var footerIndex: Int?
        for idx in stride(from: lines.count - 1, through: 0, by: -1) {
            let flat = squeezed(lines[idx]).lowercased()
            if flat.contains("esctocancel"),
               flat.contains("entertoselect") || flat.contains("spacetotoggle") || flat.contains("entertoconfirm") {
                footerIndex = idx
                break
            }
        }
        guard let anchor = footerIndex else { return nil }

        var options: [CursorPendingQuestion.Option] = []
        var highlighted: Int?
        var sawTypeSomething = false
        var allowMultiple = false
        var firstOptionLine: Int?

        let floor = max(0, anchor - 40)
        for idx in floor..<anchor {
            let trimmed = lines[idx].trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let ns = trimmed as NSString
            if let m = numberedOptRegex.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)) {
                let hasCursor = m.range(at: 1).location != NSNotFound
                let checkbox = m.range(at: 3).location != NSNotFound ? ns.substring(with: m.range(at: 3)) : ""
                let body = ns.substring(with: m.range(at: 4)).trimmingCharacters(in: .whitespaces)
                let lowerBody = body.lowercased()

                if lowerBody.hasPrefix("chat about this") || lowerBody == "next" || lowerBody == "submit" || lowerBody == "submit answers" {
                    continue
                }
                if !checkbox.isEmpty { allowMultiple = true }
                let isChecked = checkbox == "☑" || checkbox == "☒" || checkbox.lowercased() == "[x]"
                    || checkbox == "[✔]" || checkbox == "[✓]"
                if lowerBody.hasPrefix("type something") {
                    sawTypeSomething = true
                    if firstOptionLine == nil { firstOptionLine = idx }
                    if hasCursor { highlighted = options.count }
                } else {
                    if firstOptionLine == nil { firstOptionLine = idx }
                    if hasCursor { highlighted = options.count }
                    options.append(CursorPendingQuestion.Option(
                        label: body,
                        isSelected: isChecked,
                        isHighlighted: hasCursor
                    ))
                }
            }
        }
        guard sawTypeSomething, let firstOpt = firstOptionLine, !options.isEmpty else { return nil }

        // Collect question text just above option 1.
        var promptLines: [String] = []
        for idx in stride(from: firstOpt - 1, through: max(0, firstOpt - 10), by: -1) {
            let t = lines[idx].trimmingCharacters(in: .whitespaces)
            if t.isEmpty {
                if !promptLines.isEmpty { break }
                continue
            }
            if isHorizontalRule(t) || t.hasPrefix("←") || t.hasPrefix("☐") || t.hasPrefix("✔") { break }
            promptLines.append(t)
        }
        let prompt = promptLines.reversed().joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return nil }

        let key = String(squeezed(prompt).prefix(28))
        return CursorPendingQuestion(
            id: "claude-screen:\(key)",
            title: "Claude Code 提问",
            questionIndex: 0,
            totalQuestions: 1,
            prompt: prompt,
            allowMultiple: allowMultiple,
            options: options,
            highlightedIndex: min(highlighted ?? 0, options.count),
            pickerKind: .claude
        )
    }

    // MARK: - Codex & TRAE (`request_user_input`)

    private static func parseCodexOrTraeScreen(_ lines: [String], agentHint: CodingAgent?) -> CursorPendingQuestion? {
        var headerLine: Int?
        var qNum = 1
        var qTot = 1
        var inlinePrompt = ""

        for idx in stride(from: lines.count - 1, through: 0, by: -1) {
            let t = lines[idx].trimmingCharacters(in: .whitespaces)
            let ns = t as NSString
            if let m = codexQuestionHeaderRegex.firstMatch(in: t, range: NSRange(location: 0, length: ns.length)),
               m.numberOfRanges >= 3,
               let cur = Int(ns.substring(with: m.range(at: 1))),
               let tot = Int(ns.substring(with: m.range(at: 2))),
               cur >= 1, tot >= cur {
                let tail = m.range(at: 4).location != NSNotFound ? ns.substring(with: m.range(at: 4)).trimmingCharacters(in: .whitespaces) : ""
                let paren = m.range(at: 3).location != NSNotFound ? ns.substring(with: m.range(at: 3)).lowercased() : ""
                // Codex/TRAE prints `Question X/Y (N unanswered)` (no colon) whereas agy prints `Question X/Y: <prompt>`.
                if paren.contains("unanswered") || tail.isEmpty {
                    headerLine = idx
                    qNum = cur
                    qTot = tot
                    inlinePrompt = tail
                    break
                }
            }
        }
        guard let hIdx = headerLine else { return nil }

        // Require Codex/TRAE confirmation markers below header so we never match prose.
        let tailSlice = lines[(hIdx + 1)...]
        let joinedTail = tailSlice.joined(separator: "\n").lowercased()
        let isCodexOrTrae = joinedTail.contains("none of the above")
            || joinedTail.contains("以上都不是")
            || joinedTail.contains("type your answer")
            || joinedTail.contains("optionally, add details in notes")
            || joinedTail.contains("enter to submit")
            || joinedTail.contains("unanswered")
        guard isCodexOrTrae else { return nil }

        var promptParts: [String] = inlinePrompt.isEmpty ? [] : [inlinePrompt]
        var options: [CursorPendingQuestion.Option] = []
        var highlighted: Int?
        var sawCustomRow = false
        var inOptions = false

        for line in tailSlice {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { continue }
            let lower = t.lowercased()
            if lower.contains("optionally, add details in notes")
                || lower.contains("enter to submit")
                || lower.contains("esc to")
                || lower.contains("tab to") {
                break
            }
            let ns = t as NSString
            if let m = numberedOptRegex.firstMatch(in: t, range: NSRange(location: 0, length: ns.length)) {
                inOptions = true
                let hasCursor = m.range(at: 1).location != NSNotFound
                let body = ns.substring(with: m.range(at: 4)).trimmingCharacters(in: .whitespaces)
                let lowerBody = body.lowercased()
                if lowerBody.hasPrefix("none of the above")
                    || lowerBody.hasPrefix("以上都不是")
                    || lowerBody.hasPrefix("type your answer")
                    || lowerBody == "other"
                    || lowerBody.hasPrefix("other:") {
                    sawCustomRow = true
                    if hasCursor { highlighted = options.count }
                } else {
                    if hasCursor { highlighted = options.count }
                    options.append(CursorPendingQuestion.Option(label: body, isSelected: false, isHighlighted: hasCursor))
                }
            } else if !inOptions {
                promptParts.append(t)
            }
        }

        let prompt = promptParts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, (!options.isEmpty || sawCustomRow) else { return nil }

        let kind: AgentQuestionPickerKind = (agentHint == .traex || joinedTail.contains("以上都不是")) ? .traex : .codex
        let key = String(squeezed(prompt).prefix(28))
        return CursorPendingQuestion(
            id: "\(kind.rawValue)-screen:\(qNum):\(qTot):\(key)",
            title: "\(kind.displayName) 提问",
            questionIndex: qNum - 1,
            totalQuestions: qTot,
            prompt: prompt,
            allowMultiple: false,
            options: options,
            highlightedIndex: min(highlighted ?? 0, options.count),
            pickerKind: kind
        )
    }

    // MARK: - Antigravity (`agy` `ask_question`)

    private static func parseAntigravityScreen(_ lines: [String]) -> CursorPendingQuestion? {
        var headerLine: Int?
        var qNum = 1
        var qTot = 1
        var prompt = ""

        for idx in stride(from: lines.count - 1, through: 0, by: -1) {
            let t = lines[idx].trimmingCharacters(in: .whitespaces)
            let ns = t as NSString
            if let m = codexQuestionHeaderRegex.firstMatch(in: t, range: NSRange(location: 0, length: ns.length)),
               m.numberOfRanges >= 5,
               let cur = Int(ns.substring(with: m.range(at: 1))),
               let tot = Int(ns.substring(with: m.range(at: 2))),
               cur >= 1, tot >= cur {
                let tail = ns.substring(with: m.range(at: 4)).trimmingCharacters(in: .whitespaces)
                if !tail.isEmpty, t.contains(":") {
                    headerLine = idx
                    qNum = cur
                    qTot = tot
                    prompt = tail
                    break
                }
            }
        }
        guard let hIdx = headerLine else { return nil }

        var options: [CursorPendingQuestion.Option] = []
        var highlighted: Int?
        var allowMultiple = false
        for line in lines[(hIdx + 1)...] {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { continue }
            let lower = t.lowercased()
            if lower.contains("esc to") || lower.contains("enter to") || lower.contains("tab to") { break }
            let ns = t as NSString
            if let m = numberedOptRegex.firstMatch(in: t, range: NSRange(location: 0, length: ns.length)) {
                let hasCursor = m.range(at: 1).location != NSNotFound
                let checkbox = m.range(at: 3).location != NSNotFound ? ns.substring(with: m.range(at: 3)) : ""
                let body = ns.substring(with: m.range(at: 4)).trimmingCharacters(in: .whitespaces)
                if !checkbox.isEmpty { allowMultiple = true }
                let lowerBody = body.lowercased()
                if lowerBody == "other" || lowerBody.hasPrefix("other") || lowerBody == "其他" || lowerBody.hasPrefix("其他") {
                    if hasCursor { highlighted = options.count }
                } else {
                    if hasCursor { highlighted = options.count }
                    let isSelected = checkbox == "☑" || checkbox == "☒" || checkbox.lowercased() == "[x]"
                    options.append(CursorPendingQuestion.Option(label: body, isSelected: isSelected, isHighlighted: hasCursor))
                }
            }
        }
        guard !options.isEmpty else { return nil }
        let key = String(squeezed(prompt).prefix(28))
        return CursorPendingQuestion(
            id: "agy-screen:\(qNum):\(qTot):\(key)",
            title: "Antigravity 提问",
            questionIndex: qNum - 1,
            totalQuestions: qTot,
            prompt: prompt,
            allowMultiple: allowMultiple,
            options: options,
            highlightedIndex: min(highlighted ?? 0, options.count),
            pickerKind: .agy
        )
    }

    // MARK: - Unified Key Sequences Across All Agents

    public static func keyActions(
        for question: CursorPendingQuestion,
        selectedIndices: [Int],
        customText: String?,
        skip: Bool = false
    ) -> [CursorPickerAction] {
        if skip { return [.key("escape")] }

        switch question.pickerKind {
        case .cursor:
            return CursorAskQuestionParser.keyActions(
                selectedIndices: selectedIndices,
                customText: customText,
                optionCount: question.options.count,
                allowMultiple: question.allowMultiple,
                highlightedIndex: question.highlightedIndex,
                skip: false
            )

        case .claude:
            return claudeKeyActions(
                selectedIndices: selectedIndices,
                customText: customText,
                optionCount: question.options.count,
                allowMultiple: question.allowMultiple,
                highlightedIndex: question.highlightedIndex
            )

        case .codex, .traex:
            return codexKeyActions(
                selectedIndices: selectedIndices,
                customText: customText,
                optionCount: question.options.count,
                highlightedIndex: question.highlightedIndex
            )

        case .agy:
            return CursorAskQuestionParser.keyActions(
                selectedIndices: selectedIndices,
                customText: customText,
                optionCount: question.options.count,
                allowMultiple: question.allowMultiple,
                highlightedIndex: question.highlightedIndex,
                skip: false
            )
        }
    }

    /// Claude Code's `AskUserQuestion` picker:
    /// - Options at `0..<count`, `"Type something."` at `count`, `"Next"/"Submit"` at `count + 1` (multi-select).
    private static func claudeKeyActions(
        selectedIndices: [Int],
        customText: String?,
        optionCount: Int,
        allowMultiple: Bool,
        highlightedIndex: Int
    ) -> [CursorPickerAction] {
        let cleanedCustom = cleanSingleLine(customText)
        let picked = Array(Set(selectedIndices.filter { $0 >= 0 && $0 < optionCount })).sorted()
        guard cleanedCustom != nil || !picked.isEmpty else { return [] }

        var actions: [CursorPickerAction] = []
        var cursor = max(0, min(highlightedIndex, optionCount))
        func move(to target: Int) {
            if target > cursor {
                for _ in 0..<(target - cursor) { actions.append(.key("down")) }
            } else if target < cursor {
                for _ in 0..<(cursor - target) { actions.append(.key("up")) }
            }
            cursor = target
        }

        if allowMultiple {
            for opt in picked {
                move(to: opt)
                actions.append(.key("space"))
            }
            if let text = cleanedCustom {
                move(to: optionCount)
                actions.append(.text(text))
            }
            // Advance to Claude's "Next" / "Submit" row at `optionCount + 1`.
            move(to: optionCount + 1)
            actions.append(.key("enter"))
        } else if let text = cleanedCustom {
            move(to: optionCount)
            actions.append(.text(text))
            actions.append(.key("enter"))
        } else if let choice = picked.first {
            move(to: choice)
            actions.append(.key("enter"))
        }
        return actions
    }

    /// Codex / TRAE's `request_user_input` picker:
    /// - Options at `0..<count`, `"None of the above"` / custom answer row at `count`.
    private static func codexKeyActions(
        selectedIndices: [Int],
        customText: String?,
        optionCount: Int,
        highlightedIndex: Int
    ) -> [CursorPickerAction] {
        let cleanedCustom = cleanSingleLine(customText)
        let picked = Array(Set(selectedIndices.filter { $0 >= 0 && $0 < optionCount })).sorted()
        guard cleanedCustom != nil || !picked.isEmpty else { return [] }

        var actions: [CursorPickerAction] = []
        var cursor = max(0, min(highlightedIndex, optionCount))
        func move(to target: Int) {
            if target > cursor {
                for _ in 0..<(target - cursor) { actions.append(.key("down")) }
            } else if target < cursor {
                for _ in 0..<(cursor - target) { actions.append(.key("up")) }
            }
            cursor = target
        }

        if let text = cleanedCustom {
            move(to: optionCount)
            actions.append(.key("enter"))
            actions.append(.text(text))
            actions.append(.key("enter"))
        } else if let choice = picked.first {
            move(to: choice)
            actions.append(.key("enter"))
        }
        return actions
    }

    /// True when Claude Code is showing its final `"Review your answers"` / `"Submit answers"` screen.
    public static func isClaudeReviewScreen(_ rawScreen: String) -> Bool {
        let flat = squeezed(CursorAskQuestionParser.stripANSI(rawScreen)).lowercased()
        return flat.contains("reviewyouranswers") || flat.contains("submitanswers")
    }

    private static func cleanSingleLine(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let line = raw.split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return line.isEmpty ? nil : line
    }

    private static func isHorizontalRule(_ trimmed: String) -> Bool {
        trimmed.count >= 6 && trimmed.unicodeScalars.allSatisfy {
            $0 == "─" || $0 == "━" || $0 == "═" || $0 == "-" || CharacterSet.whitespaces.contains($0)
        }
    }

    private static func squeezed(_ text: String) -> String {
        String(text.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }.map(Character.init))
    }
}
