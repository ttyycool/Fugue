import Foundation

/// Cursor CLI's interactive `AskQuestion` picker (`ask-question-form.tsx`), detected from
/// Cursor's `store.db` or live terminal screen, and answered from Fugue Agents with the exact
/// keystrokes Cursor's Ink TUI expects (`5086.index.js`).
public enum DeckCursorQuestion {
    static let toolNames: Set<String> = ["AskQuestion", "ask_question"]

    // MARK: - Detection

    /// Cursor's `interaction-utils.ts` (`Q7`): strips a trailing model-supplied `"Other"` /
    /// `"Something else"` option because Cursor always appends its own freeform `"Other"` row.
    static func isTrailingOtherLabel(_ label: String) -> Bool {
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

    /// Finds an unanswered `AskQuestion` tool call at the tail of Cursor's `store.db` messages.
    public static func pendingQuestion(inCursorMessages messages: [[String: Any]]) -> DeckClaudePendingQuestion? {
        var pending: DeckClaudePendingQuestion?
        for message in messages { fold(message, into: &pending) }
        return pending
    }

    /// One message folded into the scan for the pending question (`CursorChatMemory` folds only
    /// the messages added since its last read).
    static func fold(_ message: [String: Any], into pending: inout DeckClaudePendingQuestion?) {
        let role = message["role"] as? String ?? ""
        let parts: [[String: Any]] = {
            if let list = message["content"] as? [[String: Any]] { return list }
            if let text = message["content"] as? String { return [["type": "text", "text": text]] }
            return []
        }()

        if role == "assistant" {
            var foundInMessage: DeckClaudePendingQuestion?
            for part in parts where (part["type"] as? String) == "tool-call" {
                let name = part["toolName"] as? String ?? ""
                guard toolNames.contains(name),
                      let callID = part["toolCallId"] as? String, !callID.isEmpty,
                      let args = part["args"] as? [String: Any],
                      let questions = parseStoreQuestions(args) else { continue }
                foundInMessage = DeckClaudePendingQuestion(
                    tool_use_id: callID,
                    questions: questions,
                    picker_kind: "cursor",
                    current_question: 0,
                    total_questions: questions.count,
                    highlighted_option: 0
                )
            }
            if let foundInMessage {
                pending = foundInMessage
            } else if pending != nil {
                // Model moved on to a later assistant step without waiting on the question.
                pending = nil
            }
        } else if role == "tool", let current = pending {
            for part in parts where (part["type"] as? String) == "tool-result" {
                if (part["toolCallId"] as? String) == current.tool_use_id {
                    pending = nil
                    break
                }
            }
        } else if role == "user", pending != nil {
            let raw = parts.compactMap { ($0["type"] as? String) == "text" ? ($0["text"] as? String) : nil }.joined(separator: "\n")
            if DeckLocalTrackAReader.cursorUserQuery(raw) != nil {
                pending = nil
            }
        }
    }

    static func parseStoreQuestions(_ args: [String: Any]) -> [DeckClaudePendingQuestion.Question]? {
        let title = (args["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawQuestions = (args["questions"] as? [[String: Any]]) ?? []
        let parsed = rawQuestions.enumerated().compactMap { idx, q -> DeckClaudePendingQuestion.Question? in
            let text = ((q["prompt"] as? String) ?? (q["question"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            var options = ((q["options"] as? [[String: Any]]) ?? []).compactMap { o -> DeckClaudePendingQuestion.Option? in
                guard let label = (o["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !label.isEmpty else { return nil }
                return DeckClaudePendingQuestion.Option(label: label, description: (o["description"] as? String) ?? "")
            }
            if let last = options.last, isTrailingOtherLabel(last.label) {
                options.removeLast()
            }
            let allowMultiple = (q["allow_multiple"] as? Bool)
                ?? (q["allowMultiple"] as? Bool)
                ?? (q["multiSelect"] as? Bool)
                ?? false
            let header: String
            if !title.isEmpty {
                header = rawQuestions.count > 1 ? "\(title) · \(idx + 1)/\(rawQuestions.count)" : title
            } else if rawQuestions.count > 1 {
                header = "问题 \(idx + 1)/\(rawQuestions.count)"
            } else {
                header = (q["header"] as? String) ?? ""
            }
            return DeckClaudePendingQuestion.Question(
                question: text,
                header: header,
                options: options,
                multi_select: allowMultiple
            )
        }
        return parsed.isEmpty ? nil : parsed
    }

    /// Parses Cursor CLI's live `ask-question-form.tsx` box directly from the terminal screen.
    /// Used whenever Cursor displays the picker before committing the tool-call blob to `store.db`
    /// or when the user is already part-way through a multi-question form in the terminal.
    public static func pendingQuestion(onScreen screen: String) -> DeckClaudePendingQuestion? {
        let plain = DeckTranscriptFallback.stripANSI(screen)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let allLines = plain.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let window = Array(allLines.suffix(70))
        guard !window.isEmpty else { return nil }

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

        // If a normal idle prompt sits below the form, the box is stale scrollback.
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

        // Locate `"Question X of Y"` above the footer.
        var qMetaIndex: Int?
        var questionNumber = 1
        var totalQuestions = 1
        let searchFloor = max(0, anchorIndex - 45)
        for idx in stride(from: anchorIndex - 1, through: searchFloor, by: -1) {
            let inner = stripBoxBorders(window[idx])
            if let parsed = parseQuestionOf(inner) {
                qMetaIndex = idx
                questionNumber = parsed.current
                totalQuestions = parsed.total
                break
            }
        }
        guard let qIndexLine = qMetaIndex else { return nil }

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

        var promptParts: [String] = []
        var options: [DeckClaudePendingQuestion.Option] = []
        var highlightedIndex: Int?
        var sawOther = false
        var inOptions = false
        var inOther = false

        for idx in (qIndexLine + 1)..<anchorIndex {
            let rawLine = window[idx]
            let trimmedRaw = rawLine.trimmingCharacters(in: .whitespaces)
            if isHorizontalBoxRule(trimmedRaw) { break }
            let inner = stripBoxBorders(rawLine)
            if inner.isEmpty { continue }

            if let opt = parseCheckboxOption(inner) {
                inOptions = true
                let lowerBody = opt.body.lowercased()
                if lowerBody == "other" || lowerBody.hasPrefix("other:") {
                    sawOther = true
                    inOther = true
                    if opt.hasCursor { highlightedIndex = options.count }
                } else {
                    inOther = false
                    if opt.hasCursor { highlightedIndex = options.count }
                    options.append(DeckClaudePendingQuestion.Option(label: opt.body))
                }
                continue
            }

            if !inOptions {
                if promptParts.isEmpty, let stripped = stripLeadingNumberDot(inner) {
                    promptParts.append(stripped)
                } else {
                    promptParts.append(inner)
                }
            } else if !inOther, !options.isEmpty {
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

        let header = totalQuestions > 1 ? "\(title) · 第 \(questionNumber)/\(totalQuestions) 题" : title
        let resolvedHighlighted = min(highlightedIndex ?? 0, options.count)
        let id = "cursor-screen:\(questionNumber):\(totalQuestions):\(DeckClaudeQuestion.screenKey(prompt))"
        return DeckClaudePendingQuestion(
            tool_use_id: id,
            questions: [
                DeckClaudePendingQuestion.Question(
                    question: prompt,
                    header: header,
                    options: options,
                    multi_select: allowMultiple
                )
            ],
            picker_kind: "cursor",
            current_question: questionNumber - 1,
            total_questions: totalQuestions,
            highlighted_option: resolvedHighlighted
        )
    }

    /// Combines Cursor's `store.db` (all questions at once when committed before answering) with
    /// the live terminal screen (always present while Cursor waits on `ask-question-form.tsx`).
    public static func pendingQuestion(inStore storeURL: URL?, screen: String) -> DeckClaudePendingQuestion? {
        let onScreen = pendingQuestion(onScreen: screen)
        let fromStore: DeckClaudePendingQuestion? = storeURL.flatMap { url in
            DeckLocalTrackAReader.cursorStoreRead(at: url).facts.question
        }

        if var storeQ = fromStore {
            if let screenQ = onScreen {
                // If the user is still on question 1, answer the entire form in one shot from the
                // full store metadata; otherwise follow the live screen question directly.
                if (screenQ.current_question ?? 0) == 0 {
                    storeQ.highlighted_option = screenQ.highlighted_option
                    return storeQ
                }
                return screenQ
            }
            if screen.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return storeQ
            }
            // Screen is non-empty and does not show the AskQuestion picker anymore.
            return nil
        }
        return onScreen
    }

    // MARK: - Key Sequences for Cursor CLI's Picker (`5086.index.js`)

    /// Exact keystrokes for Cursor CLI's `ask-question-form.tsx`:
    /// - `Up` / `Down`: moves `activeOptionIndex` across `0...options.count` (`options.count` is `"Other:"`).
    /// - Single-select: move to choice and press `Enter` (advances to next question, or submits on last).
    /// - Single-select custom: move to `"Other:"` (`options.count`), type text, press `Enter`.
    /// - Multi-select: `Space` toggles earlier options; `Enter` on the last picked option runs
    ///   `k(..., "select")` (idempotent add) and advances/submits; with custom text, `Space` all
    ///   picked options, move to `"Other:"`, type text, press `Enter`.
    /// - No `"Review your answers"` confirmation screen: final `Enter` submits immediately.
    public static func pickerActions(
        for question: DeckClaudePendingQuestion,
        answer: DeckClaudeQuestionAnswer,
        initialOptionIndex: Int? = nil,
        skip: Bool = false
    ) -> [DeckClaudePickerAction] {
        if skip { return [.key("escape")] }

        var actions: [DeckClaudePickerAction] = []
        let total = max(question.total_questions ?? question.questions.count, question.questions.count)
        let startQuestionIdx = question.current_question ?? 0

        for (index, q) in question.questions.enumerated() {
            let count = q.options.count
            let custom = answer.customText(index)
            let picked = answer.picked(index, optionCount: count)
            var cursor = index == 0 ? max(0, min(initialOptionIndex ?? question.highlighted_option ?? 0, count)) : 0

            func move(to target: Int) {
                let clamped = max(0, min(target, count))
                if clamped > cursor {
                    for _ in 0..<(clamped - cursor) { actions.append(.key("down")) }
                } else if clamped < cursor {
                    for _ in 0..<(cursor - clamped) { actions.append(.key("up")) }
                }
                cursor = clamped
            }

            if q.multi_select {
                if let custom {
                    for opt in picked {
                        move(to: opt)
                        actions.append(.key("space"))
                    }
                    move(to: count)
                    actions.append(.text(custom))
                    actions.append(.key("enter"))
                } else if let last = picked.last {
                    for opt in picked.dropLast() {
                        move(to: opt)
                        actions.append(.key("space"))
                    }
                    move(to: last)
                    actions.append(.key("enter"))
                }
            } else if let custom {
                move(to: count)
                actions.append(.text(custom))
                actions.append(.key("enter"))
            } else {
                move(to: picked.first ?? 0)
                actions.append(.key("enter"))
            }

            if index + 1 < question.questions.count {
                let nextHuman = startQuestionIdx + index + 2
                actions.append(.waitForScreen(["Question \(nextHuman) of \(total)"]))
            }
        }
        return actions
    }

    static func pickerIsReady(_ screen: String, for question: DeckClaudePendingQuestion) -> (ready: Bool, highlighted: Int?) {
        guard let live = pendingQuestion(onScreen: screen),
              let first = question.questions.first else {
            return (false, nil)
        }
        let flat = DeckClaudeQuestion.squeezed(DeckClaudeQuestion.bottom(of: screen, lines: 70))
        let matchesPrompt = flat.contains(DeckClaudeQuestion.screenKey(first.question))
        return (matchesPrompt, live.highlighted_option)
    }

    static func deliver(
        _ answer: DeckClaudeQuestionAnswer,
        to question: DeckClaudePendingQuestion,
        driver: DeckStore.ClaudeTerminalDriver,
        stillPending: @Sendable () async -> Bool,
        skip: Bool = false,
        pause: @Sendable (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0 * 1_000_000) }
    ) async throws {
        guard await stillPending() else { throw DeckClaudeQuestion.DeliveryFailure.alreadyAnswered }
        var liveHighlighted: Int?
        var ready = false
        for attempt in 0..<10 {
            if attempt > 0 { await pause(120) }
            let check = pickerIsReady(await driver.screen(), for: question)
            if check.ready {
                ready = true
                liveHighlighted = check.highlighted
                break
            }
        }
        guard ready else { throw DeckClaudeQuestion.DeliveryFailure.pickerNotShown }
        guard await stillPending() else { throw DeckClaudeQuestion.DeliveryFailure.alreadyAnswered }

        for action in DeckClaudePickerAction.submittingText(pickerActions(for: question, answer: answer, initialOptionIndex: liveHighlighted, skip: skip)) {
            switch action {
            case .key("space"):
                try await driver.raw(" ")
                await pause(70)
            case .key(let name):
                try await driver.key(name)
                await pause(name == "enter" ? 220 : 70)
            case .submitText(let text):
                try await driver.typeAndSubmit(text)
                await pause(220)
            case .text(let text):
                try await driver.raw(text)
                await pause(160)
            case .waitForScreen(let tokens):
                for attempt in 0..<20 {
                    if attempt > 0 { await pause(100) }
                    if DeckClaudeQuestion.screenShows(tokens, in: await driver.screen()) { break }
                }
            case .enterIfScreenShows:
                break  // Claude Code's review only; this picker has none.
            }
        }
    }

    // MARK: - Screen Parsing Helpers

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

    private static func parseQuestionOf(_ inner: String) -> (current: Int, total: Int)? {
        let parts = inner.split(whereSeparator: \.isWhitespace)
        guard parts.count == 4,
              parts[0].lowercased() == "question",
              parts[2].lowercased() == "of",
              let current = Int(parts[1]),
              let total = Int(parts[3]),
              current >= 1, total >= current else { return nil }
        return (current, total)
    }

    private static func parseCheckboxOption(_ inner: String) -> (hasCursor: Bool, isSelected: Bool, body: String)? {
        var rest = inner[...]
        var hasCursor = false
        if let first = rest.first, first == "›" || first == ">" || first == "❯" {
            hasCursor = true
            rest = rest.dropFirst().drop(while: \.isWhitespace)
        }
        guard rest.hasPrefix("[") else { return nil }
        let afterOpen = rest.index(after: rest.startIndex)
        guard afterOpen < rest.endIndex else { return nil }
        let mark = rest[afterOpen]
        guard mark == " " || mark == "x" || mark == "X" else { return nil }
        let closeIdx = rest.index(after: afterOpen)
        guard closeIdx < rest.endIndex, rest[closeIdx] == "]" else { return nil }
        let body = rest[rest.index(after: closeIdx)...].trimmingCharacters(in: .whitespaces)
        return (hasCursor, mark == "x" || mark == "X", body)
    }

    private static func stripLeadingNumberDot(_ inner: String) -> String? {
        let digits = inner.prefix(while: \.isNumber)
        guard !digits.isEmpty else { return nil }
        let afterDigits = inner[digits.endIndex...]
        guard afterDigits.hasPrefix(". ") else { return nil }
        return String(afterDigits.dropFirst(2)).trimmingCharacters(in: .whitespaces)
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
}
