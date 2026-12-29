import Foundation

/// Interactive Q&A support in Fugue Agents for Antigravity (`agy` `ask_question`) and Codex/TRAE
/// terminal tabs (`request_user_input`).
public enum DeckAntigravityQuestion {
    /// Extracts an unanswered `ask_question` tool call from Antigravity's transcript, the one the
    /// conversation is read from (`DeckLocalTrackAReader.antigravityLogURL`: the full log when it
    /// exists), falling back to its live terminal screen (`Question X/Y: <prompt>`).
    public static func pendingQuestion(inLog logURL: URL?, screen: String) -> DeckClaudePendingQuestion? {
        if let logURL, let fromLog = pendingQuestion(inLogFile: logURL) {
            return fromLog
        }
        return pendingQuestion(onScreen: screen)
    }

    public static func pendingQuestion(inLogFile url: URL) -> DeckClaudePendingQuestion? {
        DeckRolloutQuestions.read(url, kind: "agy", marker: "ask_question", span: 512 << 10) {
            pendingQuestion(inLogLines: $0)
        }
    }

    public static func pendingQuestion(inLogLines lines: [String]) -> DeckClaudePendingQuestion? {
        var pending: DeckClaudePendingQuestion?
        for line in lines {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = obj["type"] as? String else { continue }
            switch type {
            case "PLANNER_RESPONSE":
                var found: DeckClaudePendingQuestion?
                let stepIdx = (obj["step_index"] as? Int) ?? 0
                for tc in (obj["tool_calls"] as? [[String: Any]]) ?? []
                where (tc["name"] as? String) == "ask_question" {
                    let args = tc["args"] as? [String: Any]
                    // A list in the full log; the compact log JSON-encodes it into a string. The
                    // id below is the same from either.
                    let rawQs = (args?["questions"] as? [[String: Any]])
                        ?? (args?["questions"] as? String).flatMap { $0.data(using: .utf8) }
                            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [[String: Any]] }
                        ?? []
                    let questions = rawQs.enumerated().compactMap { idx, q -> DeckClaudePendingQuestion.Question? in
                        let prompt = ((q["question"] as? String) ?? (q["prompt"] as? String) ?? "")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !prompt.isEmpty else { return nil }
                        var opts: [DeckClaudePendingQuestion.Option] = []
                        if let strOpts = q["options"] as? [String] {
                            opts = strOpts.map { DeckClaudePendingQuestion.Option(label: $0) }
                        } else if let objOpts = q["options"] as? [[String: Any]] {
                            opts = objOpts.compactMap { o in
                                (o["label"] as? String).map {
                                    DeckClaudePendingQuestion.Option(label: $0, description: (o["description"] as? String) ?? "")
                                }
                            }
                        }
                        if let last = opts.last, DeckCursorQuestion.isTrailingOtherLabel(last.label) {
                            opts.removeLast()
                        }
                        let multi = (q["is_multi_select"] as? Bool) ?? (q["allow_multiple"] as? Bool) ?? false
                        let header = rawQs.count > 1 ? "问题 \(idx + 1)/\(rawQs.count)" : "Antigravity"
                        return DeckClaudePendingQuestion.Question(
                            question: prompt,
                            header: header,
                            options: opts,
                            multi_select: multi
                        )
                    }
                    if !questions.isEmpty {
                        found = DeckClaudePendingQuestion(
                            tool_use_id: "agy-ask-\(stepIdx)-\(DeckClaudeQuestion.screenKey(questions[0].question))",
                            questions: questions,
                            picker_kind: "agy",
                            current_question: 0,
                            total_questions: questions.count,
                            highlighted_option: 0
                        )
                    }
                }
                pending = found
            case "GENERIC", "USER_INPUT":
                pending = nil
            default:
                break
            }
        }
        return pending
    }

    public static func pendingQuestion(onScreen screen: String) -> DeckClaudePendingQuestion? {
        let plain = DeckTranscriptFallback.stripANSI(screen)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = Array(plain.split(separator: "\n", omittingEmptySubsequences: false).map(String.init).suffix(60))
        guard !lines.isEmpty else { return nil }

        var headerLine: Int?
        var qNum = 1
        var qTot = 1
        var prompt = ""
        for idx in stride(from: lines.count - 1, through: 0, by: -1) {
            let t = lines[idx].trimmingCharacters(in: .whitespaces)
            guard t.lowercased().hasPrefix("question "), let colon = t.firstIndex(of: ":") else { continue }
            let prefix = t[t.index(t.startIndex, offsetBy: 9)..<colon].trimmingCharacters(in: .whitespaces)
            let parts = prefix.split(separator: "/")
            guard parts.count == 2, let cur = Int(parts[0]), let tot = Int(parts[1]), cur >= 1, tot >= cur else { continue }
            let rest = t[t.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !rest.isEmpty else { continue }
            headerLine = idx
            qNum = cur
            qTot = tot
            prompt = rest
            break
        }
        guard let hIdx = headerLine else { return nil }

        var options: [DeckClaudePendingQuestion.Option] = []
        var highlighted: Int?
        var allowMultiple = false
        for line in lines[(hIdx + 1)...] {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { continue }
            let lower = t.lowercased()
            if lower.contains("esc to") || lower.contains("enter to") { break }
            if let parsed = DeckCodexTerminalQuestion.parseNumberedOption(t) {
                if parsed.hasCheckbox { allowMultiple = true }
                let low = parsed.label.lowercased()
                if low == "other" || low.hasPrefix("other") || low == "其他" || low.hasPrefix("其他") {
                    if parsed.highlighted { highlighted = options.count }
                } else {
                    if parsed.highlighted { highlighted = options.count }
                    options.append(DeckClaudePendingQuestion.Option(label: parsed.label))
                }
            }
        }
        guard !options.isEmpty else { return nil }
        return DeckClaudePendingQuestion(
            tool_use_id: "agy-screen:\(qNum):\(qTot):\(DeckClaudeQuestion.screenKey(prompt))",
            questions: [
                DeckClaudePendingQuestion.Question(
                    question: prompt,
                    header: qTot > 1 ? "Antigravity · 第 \(qNum)/\(qTot) 题" : "Antigravity",
                    options: options,
                    multi_select: allowMultiple
                )
            ],
            picker_kind: "agy",
            current_question: qNum - 1,
            total_questions: qTot,
            highlighted_option: min(highlighted ?? 0, options.count)
        )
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
        let actions = DeckCursorQuestion.pickerActions(
            for: question,
            answer: answer,
            initialOptionIndex: question.highlighted_option ?? 0,
            skip: skip
        )
        for action in DeckClaudePickerAction.submittingText(actions) {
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
                for attempt in 0..<15 {
                    if attempt > 0 { await pause(100) }
                    if DeckClaudeQuestion.screenShows(tokens, in: await driver.screen()) { break }
                }
            case .enterIfScreenShows:
                break  // Claude Code's review only; this picker has none.
            }
        }
    }
}

/// Cache only the parsed card (including "no question"), never the rollout bytes or the
/// live screen selection. A tab refresh checks its agent’s log even when only the screen changed.
enum DeckRolloutQuestions {
    private static let cache = DeckFileStampCache<DeckClaudePendingQuestion?>()

    static func read(_ url: URL, kind: String, marker: String, span: UInt64,
                     parse: ([String]) -> DeckClaudePendingQuestion?) -> DeckClaudePendingQuestion? {
        cache.value(parser: marker + ":" + kind, url: url) {
            guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
            defer { try? handle.close() }
            guard let size = try? handle.seekToEnd() else { return nil }
            let offset = size > span ? size - span : 0
            guard (try? handle.seek(toOffset: offset)) != nil,
                  let data = try? handle.read(upToCount: Int(span)),
                  data.range(of: Data(marker.utf8)) != nil else { return nil }
            // As before, skip the incomplete record where a bounded read starts.
            let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
            return parse(lines.dropFirst(offset > 0 ? 1 : 0).map(String.init))
        }
    }
}

/// Interactive Q&A support in Fugue Agents for Codex and TRAE running in terminal tabs
/// (`request_user_input` rollout tool calls and bottom-pane `Question X/Y` pickers).
public enum DeckCodexTerminalQuestion {
    public static func pendingQuestion(
        inRollout rolloutURL: URL?,
        screen: String,
        pickerKind: String = "codex"
    ) -> DeckClaudePendingQuestion? {
        let onScreen = pendingQuestion(onScreen: screen, pickerKind: pickerKind)
        if let rolloutURL, var fromLog = pendingQuestion(inRolloutFile: rolloutURL, pickerKind: pickerKind) {
            if let onScreen {
                if (onScreen.current_question ?? 0) == 0 {
                    fromLog.highlighted_option = onScreen.highlighted_option
                    return fromLog
                }
                return onScreen
            }
            if screen.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return fromLog
            }
        }
        return onScreen
    }

    public static func pendingQuestion(inRolloutFile url: URL, pickerKind: String = "codex") -> DeckClaudePendingQuestion? {
        DeckRolloutQuestions.read(url, kind: pickerKind, marker: "request_user_input", span: 512 << 10) {
            pendingQuestion(inRolloutLines: $0, pickerKind: pickerKind)
        }
    }

    public static func pendingQuestion(inRolloutLines lines: [String], pickerKind: String = "codex") -> DeckClaudePendingQuestion? {
        var pending: DeckClaudePendingQuestion?
        for line in lines {
            guard line.contains("request_user_input") || pending != nil,
                  let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let payload = (obj["payload"] as? [String: Any]) ?? obj
            let ptype = (payload["type"] as? String) ?? ""
            if ptype == "function_call", (payload["name"] as? String) == "request_user_input" {
                let callID = (payload["call_id"] as? String) ?? (payload["id"] as? String) ?? ""
                guard !callID.isEmpty else { continue }
                let argsObj: [String: Any]?
                if let dict = payload["arguments"] as? [String: Any] {
                    argsObj = dict
                } else if let str = payload["arguments"] as? String,
                          let argData = str.data(using: .utf8) {
                    argsObj = try? JSONSerialization.jsonObject(with: argData) as? [String: Any]
                } else {
                    argsObj = nil
                }
                let rawQs = (argsObj?["questions"] as? [[String: Any]]) ?? []
                let questions = rawQs.compactMap { q -> DeckClaudePendingQuestion.Question? in
                    let prompt = ((q["question"] as? String) ?? (q["prompt"] as? String) ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !prompt.isEmpty else { return nil }
                    let opts = ((q["options"] as? [[String: Any]]) ?? []).compactMap { o -> DeckClaudePendingQuestion.Option? in
                        guard let label = (o["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                              !label.isEmpty else { return nil }
                        return DeckClaudePendingQuestion.Option(label: label, description: (o["description"] as? String) ?? "")
                    }
                    return DeckClaudePendingQuestion.Question(
                        question: prompt,
                        header: (q["header"] as? String) ?? "",
                        options: opts,
                        multi_select: false
                    )
                }
                if !questions.isEmpty {
                    pending = DeckClaudePendingQuestion(
                        tool_use_id: callID,
                        questions: questions,
                        picker_kind: pickerKind,
                        current_question: 0,
                        total_questions: questions.count,
                        highlighted_option: 0
                    )
                }
            } else if ptype == "function_call_output", let cur = pending {
                if (payload["call_id"] as? String) == cur.tool_use_id {
                    pending = nil
                }
            } else if ptype == "user_message", pending != nil {
                pending = nil
            }
        }
        return pending
    }

    public static func pendingQuestion(onScreen screen: String, pickerKind: String = "codex") -> DeckClaudePendingQuestion? {
        let plain = DeckTranscriptFallback.stripANSI(screen)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = Array(plain.split(separator: "\n", omittingEmptySubsequences: false).map(String.init).suffix(60))
        guard !lines.isEmpty else { return nil }

        var headerLine: Int?
        var qNum = 1
        var qTot = 1
        for idx in stride(from: lines.count - 1, through: 0, by: -1) {
            let t = lines[idx].trimmingCharacters(in: .whitespaces)
            guard t.lowercased().hasPrefix("question ") else { continue }
            let afterQ = t.dropFirst(9).trimmingCharacters(in: .whitespaces)
            let token = afterQ.prefix { $0.isNumber || $0 == "/" }
            let parts = token.split(separator: "/")
            guard parts.count == 2, let cur = Int(parts[0]), let tot = Int(parts[1]), cur >= 1, tot >= cur else { continue }
            let rest = afterQ.dropFirst(token.count).trimmingCharacters(in: .whitespaces)
            if rest.isEmpty || rest.lowercased().contains("unanswered") {
                headerLine = idx
                qNum = cur
                qTot = tot
                break
            }
        }
        guard let hIdx = headerLine else { return nil }

        let tail = lines[(hIdx + 1)...]
        let joinedTail = tail.joined(separator: "\n").lowercased()
        guard joinedTail.contains("none of the above")
                || joinedTail.contains("以上都不是")
                || joinedTail.contains("type your answer")
                || joinedTail.contains("optionally, add details in notes")
                || joinedTail.contains("enter to submit") else { return nil }

        var promptParts: [String] = []
        var options: [DeckClaudePendingQuestion.Option] = []
        var highlighted: Int?
        var sawCustom = false
        var inOptions = false

        for line in tail {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { continue }
            let lower = t.lowercased()
            if lower.contains("optionally, add details in notes")
                || lower.contains("enter to submit")
                || lower.contains("esc to") {
                break
            }
            if let parsed = parseNumberedOption(t) {
                inOptions = true
                let low = parsed.label.lowercased()
                if low.hasPrefix("none of the above")
                    || low.hasPrefix("以上都不是")
                    || low.hasPrefix("type your answer")
                    || low == "other" || low.hasPrefix("other:") {
                    sawCustom = true
                    if parsed.highlighted { highlighted = options.count }
                } else {
                    if parsed.highlighted { highlighted = options.count }
                    options.append(DeckClaudePendingQuestion.Option(label: parsed.label))
                }
            } else if !inOptions {
                promptParts.append(t)
            }
        }

        let prompt = promptParts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, (!options.isEmpty || sawCustom) else { return nil }
        let kind = joinedTail.contains("以上都不是") ? "traex" : pickerKind
        let title = kind == "traex" ? "TRAE" : "Codex"
        return DeckClaudePendingQuestion(
            tool_use_id: "\(kind)-screen:\(qNum):\(qTot):\(DeckClaudeQuestion.screenKey(prompt))",
            questions: [
                DeckClaudePendingQuestion.Question(
                    question: prompt,
                    header: qTot > 1 ? "\(title) · 第 \(qNum)/\(qTot) 题" : title,
                    options: options,
                    multi_select: false
                )
            ],
            picker_kind: kind,
            current_question: qNum - 1,
            total_questions: qTot,
            highlighted_option: min(highlighted ?? 0, options.count)
        )
    }

    static func parseNumberedOption(_ trimmed: String) -> (highlighted: Bool, hasCheckbox: Bool, label: String)? {
        var rest = trimmed[...]
        var highlighted = false
        if let first = rest.first, first == "❯" || first == "›" || first == ">" || first == "▶" {
            highlighted = true
            rest = rest.dropFirst().drop(while: \.isWhitespace)
        }
        let digits = rest.prefix(while: \.isNumber)
        guard !digits.isEmpty else { return nil }
        rest = rest.dropFirst(digits.count)
        guard let punct = rest.first, punct == "." || punct == ")" else { return nil }
        rest = rest.dropFirst().drop(while: \.isWhitespace)
        var hasCheckbox = false
        if rest.hasPrefix("☐") || rest.hasPrefix("☑") || rest.hasPrefix("☒") {
            hasCheckbox = true
            rest = rest.dropFirst().drop(while: \.isWhitespace)
        } else if rest.hasPrefix("[ ]") || rest.hasPrefix("[x]") || rest.hasPrefix("[X]") {
            hasCheckbox = true
            rest = rest.dropFirst(3).drop(while: \.isWhitespace)
        }
        let label = String(rest).trimmingCharacters(in: .whitespaces)
        return label.isEmpty ? nil : (highlighted, hasCheckbox, label)
    }

    public static func pickerActions(
        for question: DeckClaudePendingQuestion,
        answer: DeckClaudeQuestionAnswer,
        initialOptionIndex: Int? = nil,
        skip: Bool = false
    ) -> [DeckClaudePickerAction] {
        if skip { return [.key("escape")] }
        var actions: [DeckClaudePickerAction] = []
        let total = max(question.total_questions ?? question.questions.count, question.questions.count)
        let startIdx = question.current_question ?? 0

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
            if let custom {
                move(to: count) // "None of the above" / custom row
                actions.append(.key("enter"))
                actions.append(.text(custom))
                actions.append(.key("enter"))
            } else {
                move(to: picked.first ?? 0)
                actions.append(.key("enter"))
            }
            if index + 1 < question.questions.count {
                actions.append(.waitForScreen(["Question \(startIdx + index + 2)/\(total)"]))
            }
        }
        return actions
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
        let liveScreen = await driver.screen()
        let liveHighlighted = pendingQuestion(onScreen: liveScreen, pickerKind: question.picker_kind ?? "codex")?.highlighted_option
        let actions = pickerActions(
            for: question,
            answer: answer,
            initialOptionIndex: liveHighlighted ?? question.highlighted_option ?? 0,
            skip: skip
        )
        for action in DeckClaudePickerAction.submittingText(actions) {
            switch action {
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
                for attempt in 0..<15 {
                    if attempt > 0 { await pause(100) }
                    if DeckClaudeQuestion.screenShows(tokens, in: await driver.screen()) { break }
                }
            case .enterIfScreenShows:
                break  // Claude Code's review only; this picker has none.
            }
        }
    }
}
