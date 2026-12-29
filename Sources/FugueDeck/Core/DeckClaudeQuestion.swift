import Foundation

/// A question Claude Code is asking in its terminal with its AskUserQuestion tool and that the
/// user has not answered yet. Claude Code logs the tool call before it shows its picker and the
/// answer (or the cancel) as the call's result, so a call with no result is a question still
/// waiting. The keys match fugue-server's `pending_question` (`dual_track.rs`).
public struct DeckClaudePendingQuestion: Codable, Equatable, Sendable, Identifiable {
    public struct Option: Codable, Equatable, Sendable {
        public var label: String
        public var description: String

        public init(label: String, description: String = "") {
            self.label = label
            self.description = description
        }

        private enum CodingKeys: String, CodingKey { case label, description }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            label = try c.decode(String.self, forKey: .label)
            description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        }
    }

    public struct Question: Codable, Equatable, Sendable {
        public var question: String
        public var header: String
        public var options: [Option]
        public var multi_select: Bool

        public init(question: String, header: String = "", options: [Option], multi_select: Bool = false) {
            self.question = question
            self.header = header
            self.options = options
            self.multi_select = multi_select
        }

        private enum CodingKeys: String, CodingKey { case question, header, options, multi_select }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            question = try c.decode(String.self, forKey: .question)
            header = try c.decodeIfPresent(String.self, forKey: .header) ?? ""
            options = try c.decodeIfPresent([Option].self, forKey: .options) ?? []
            multi_select = try c.decodeIfPresent(Bool.self, forKey: .multi_select) ?? false
        }
    }

    /// The tool call's id: the same question across refreshes, and the one an answer is for.
    public var tool_use_id: String
    public var questions: [Question]
    /// Which terminal picker owns this question: `"claude"` (nil/default) or `"cursor"`.
    public var picker_kind: String? = nil
    /// 0-based active question index when stepped one question at a time from Cursor's live screen.
    public var current_question: Int? = nil
    /// Total number of questions in the active Cursor form.
    public var total_questions: Int? = nil
    /// 0-based row currently focused in Cursor's live picker (`› [...]`).
    public var highlighted_option: Int? = nil

    public var id: String { tool_use_id }
    public var isCursor: Bool { picker_kind == "cursor" }
    public var supportsSkip: Bool {
        switch picker_kind {
        case "cursor", "codex", "traex", "agy": return true
        default: return false
        }
    }
    /// Codex's async question (`request_user_input_async`): answered with a reply message, not
    /// keys (`DeckCodexAsyncQuestion`).
    public var isAsyncQuestion: Bool { DeckCodexAsyncQuestion.isAsyncPicker(picker_kind) }
    public var agentDisplayName: String {
        switch picker_kind {
        case "cursor": return "Cursor"
        case "codex", "codex_async": return "Codex"
        case "traex", "traex_async": return "TRAE"
        case "agy": return "Antigravity"
        default: return "Claude Code"
        }
    }

    public init(
        tool_use_id: String,
        questions: [Question],
        picker_kind: String? = nil,
        current_question: Int? = nil,
        total_questions: Int? = nil,
        highlighted_option: Int? = nil
    ) {
        self.tool_use_id = tool_use_id
        self.questions = questions
        self.picker_kind = picker_kind
        self.current_question = current_question
        self.total_questions = total_questions
        self.highlighted_option = highlighted_option
    }

    private enum CodingKeys: String, CodingKey {
        case tool_use_id, questions, picker_kind, current_question, total_questions, highlighted_option
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tool_use_id = try c.decode(String.self, forKey: .tool_use_id)
        questions = try c.decode([Question].self, forKey: .questions)
        picker_kind = try c.decodeIfPresent(String.self, forKey: .picker_kind)
        current_question = try c.decodeIfPresent(Int.self, forKey: .current_question)
        total_questions = try c.decodeIfPresent(Int.self, forKey: .total_questions)
        highlighted_option = try c.decodeIfPresent(Int.self, forKey: .highlighted_option)
    }
}

/// What the user picked on the card: per question, the options' indices and an optional text of
/// their own ("Type something." in Claude's picker).
public struct DeckClaudeQuestionAnswer: Equatable, Sendable {
    public var selected: [[Int]]
    public var custom: [String?]

    public init(selected: [[Int]], custom: [String?] = []) {
        self.selected = selected
        self.custom = custom
    }

    /// The answer as the card holds it, to show it again.
    var selectionByQuestion: [Int: Set<Int>] {
        Dictionary(uniqueKeysWithValues: selected.enumerated().map { ($0.offset, Set($0.element)) })
    }

    var customByQuestion: [Int: String] {
        Dictionary(uniqueKeysWithValues: custom.enumerated().compactMap { i, text in text.map { (i, $0) } })
    }

    func picked(_ index: Int, optionCount: Int) -> [Int] {
        guard selected.indices.contains(index) else { return [] }
        return Array(Set(selected[index].filter { $0 >= 0 && $0 < optionCount })).sorted()
    }

    /// The user's own text for a question, on one line: a newline would submit the picker early.
    func customText(_ index: Int) -> String? {
        guard custom.indices.contains(index), let raw = custom[index] else { return nil }
        let line = raw.split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return line.isEmpty ? nil : line
    }

    /// An async question's answers as its reply carries them: per question, the user's own text,
    /// else the option picked.
    public func asyncReplyEntries(for question: DeckClaudePendingQuestion) -> [(index: Int, question: String, answer: String)] {
        question.questions.indices.compactMap { i in
            let q = question.questions[i]
            guard let answer = customText(i) ?? picked(i, optionCount: q.options.count).first.map({ q.options[$0].label }) else { return nil }
            return (i, q.question, answer)
        }
    }

    /// Every question has an answer: an option, or text of the user's own.
    public func isComplete(for question: DeckClaudePendingQuestion) -> Bool {
        question.questions.indices.allSatisfy { i in
            customText(i) != nil || !picked(i, optionCount: question.questions[i].options.count).isEmpty
        }
    }
}

/// One step of answering Claude Code's picker from outside the terminal.
public enum DeckClaudePickerAction: Equatable, Sendable {
    /// "down", "enter" or "space".
    case key(String)
    /// Text typed into the picker's own-answer row.
    case text(String)
    /// Waits (a short while, best effort) for one of these to show on the screen.
    case waitForScreen([String])
    /// Waits like `waitForScreen`, then presses Enter only if one of these showed: a screen
    /// that some versions of Claude Code show and others skip.
    case enterIfScreenShows([String])
    /// Text of the user's own and the Enter that sends it, typed and submitted as a prompt is
    /// (`ClaudeTerminalDriver.typeAndSubmit`): on a server with `block.submit_prompt`, Enter once
    /// the picker's field shows the text. Made by `submittingText`, not by `pickerActions`.
    case submitText(String)

    /// `actions` with each `.text` that an Enter follows joined with it into `.submitText`.
    static func submittingText(_ actions: [DeckClaudePickerAction]) -> [DeckClaudePickerAction] {
        var out: [DeckClaudePickerAction] = []
        for action in actions {
            if action == .key("enter"), case .text(let text)? = out.last {
                out[out.count - 1] = .submitText(text)
            } else {
                out.append(action)
            }
        }
        return out
    }
}

public enum DeckClaudeQuestion {
    static let toolName = "AskUserQuestion"

    // MARK: Finding the question in Claude Code's log

    /// The AskUserQuestion call at the end of a Claude Code log (`~/.claude/projects/…/<id>.jsonl`)
    /// that has no result yet. A result for it (answered, or cancelled with Esc), a prompt typed
    /// after it, or a later reply from the model (Claude went on without it: interrupted, resumed)
    /// means it is no longer asked. Results of other calls made alongside it do not.
    public static func pendingQuestion(inLogLines lines: [String]) -> DeckClaudePendingQuestion? {
        var state = QuestionFold()
        for line in lines { fold(line, at: 0, into: &state) }
        return state.pending?.question
    }

    /// What the scan for the pending question carries from one record to the next: the question
    /// asked and not answered yet, the reply it belongs to, and where its record starts.
    struct QuestionFold: Equatable {
        var pending: (question: DeckClaudePendingQuestion, messageID: String?, offset: Int)?

        static func == (a: QuestionFold, b: QuestionFold) -> Bool {
            a.pending?.question == b.pending?.question && a.pending?.messageID == b.pending?.messageID
                && a.pending?.offset == b.pending?.offset
        }
    }

    /// One record of the log (the line starting at `offset`) folded into the scan
    /// (`pendingQuestion(inLogLines:)` folds every line of its window this way).
    ///
    /// The state after a window depends on its earlier records only through the question still
    /// pending: a read that starts later in the log gives the same question when its record is
    /// in that later window, and none otherwise (a question is set the same way whatever was
    /// pending; nothing after it cleared it; nothing later set one).
    static func fold(_ line: String, at offset: Int, into state: inout QuestionFold) {
        guard let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let kind = obj["type"] as? String,
              (obj["isSidechain"] as? Bool) != true else { return }
        let message = obj["message"] as? [String: Any]
        if kind == "assistant" {
            let messageID = message?["id"] as? String
            // Claude Code logs each block of a reply as its own record with the reply's id.
            if let current = state.pending, messageID == nil || messageID != current.messageID {
                state.pending = nil
            }
            for item in (message?["content"] as? [[String: Any]]) ?? []
            where (item["type"] as? String) == "tool_use" && (item["name"] as? String) == toolName {
                if let id = item["id"] as? String, !id.isEmpty,
                   let questions = parseQuestions(item["input"] as? [String: Any]) {
                    state.pending = (DeckClaudePendingQuestion(tool_use_id: id, questions: questions), messageID, offset)
                }
            }
        } else if kind == "user", let current = state.pending {
            if (obj["isMeta"] as? Bool) == true { return }
            if let text = message?["content"] as? String {
                if !text.isEmpty { state.pending = nil }
                return
            }
            let blocks = (message?["content"] as? [[String: Any]]) ?? []
            let results = blocks.filter { ($0["type"] as? String) == "tool_result" }
            if results.contains(where: { ($0["tool_use_id"] as? String) == current.question.tool_use_id }) {
                state.pending = nil
            } else if results.isEmpty, blocks.contains(where: { ($0["type"] as? String) == "text" }) {
                state.pending = nil
            }
        }
    }

    static func parseQuestions(_ input: [String: Any]?) -> [DeckClaudePendingQuestion.Question]? {
        let raw = (input?["questions"] as? [[String: Any]]) ?? []
        let questions = raw.compactMap { q -> DeckClaudePendingQuestion.Question? in
            guard let text = q["question"] as? String, !text.isEmpty else { return nil }
            let options = ((q["options"] as? [[String: Any]]) ?? []).compactMap { o -> DeckClaudePendingQuestion.Option? in
                guard let label = o["label"] as? String else { return nil }
                return DeckClaudePendingQuestion.Option(label: label, description: (o["description"] as? String) ?? "")
            }
            return DeckClaudePendingQuestion.Question(
                question: text,
                header: (q["header"] as? String) ?? "",
                options: options,
                multi_select: (q["multiSelect"] as? Bool) ?? false
            )
        }
        return questions.isEmpty ? nil : questions
    }

    // MARK: Keys for Claude Code's picker

    /// The keys that give `answer` in Claude Code's picker (checked against Claude Code 2.1.337
    /// and 2.1.340), starting on the first question with the cursor on its first option:
    /// - rows are the options, then "Type something." / "Type something else" (row N), then for
    ///   a multi-select question "Next"/"Submit" (row N + 1); 2.1.337 has "Chat about this" below;
    /// - one choice: Down to it, Enter (which moves on to the next question);
    /// - several: Down to each, Space; then Down to row N + 1, Enter. Enter on an option of a
    ///   multi-select question only toggles it;
    /// - own text: Down to row N and type. Typing checks the row of a multi-select question, so
    ///   no Enter there (Enter would uncheck it); a single-choice question takes Enter;
    /// - with more than one question Claude shows its review ("Submit answers" selected): Enter.
    ///   A lone multi-select question has one in 2.1.337 but not in 2.1.340, where "Submit"
    ///   already sends the answer: Enter only if the review shows, never into the prompt.
    public static func pickerActions(for question: DeckClaudePendingQuestion, answer: DeckClaudeQuestionAnswer) -> [DeckClaudePickerAction] {
        var actions: [DeckClaudePickerAction] = []
        func down(_ count: Int) {
            for _ in 0..<max(0, count) { actions.append(.key("down")) }
        }
        for (index, q) in question.questions.enumerated() {
            let count = q.options.count
            let custom = answer.customText(index)
            let picked = answer.picked(index, optionCount: count)
            if q.multi_select {
                var cursor = 0
                for option in picked {
                    down(option - cursor)
                    actions.append(.key("space"))
                    cursor = option
                }
                if let custom {
                    down(count - cursor)
                    actions.append(.text(custom))
                    cursor = count
                }
                down(count + 1 - cursor)
                actions.append(.key("enter"))
            } else if let custom {
                down(count)
                actions.append(.text(custom))
                actions.append(.key("enter"))
            } else {
                down(picked.first ?? 0)
                actions.append(.key("enter"))
            }
            if index + 1 < question.questions.count {
                actions.append(.waitForScreen([screenKey(question.questions[index + 1].question)]))
            }
        }
        if question.questions.count > 1 {
            actions.append(.waitForScreen(reviewTokens))
            actions.append(.key("enter"))
        } else if question.questions.contains(where: \.multi_select) {
            actions.append(.enterIfScreenShows(reviewTokens))
        }
        return actions
    }

    // MARK: Reading the screen

    /// Text compared without its spaces and line breaks: the terminal wraps a long question
    /// wherever it reaches the edge, between words or inside them.
    static func squeezed(_ text: String) -> String {
        String(text.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }.map(Character.init))
    }

    /// The start of a question as the picker shows it.
    static func screenKey(_ question: String) -> String {
        String(squeezed(question).prefix(24))
    }

    /// The bottom of the screen, where Claude Code draws its picker.
    static func bottom(of screen: String, lines: Int = 60) -> String {
        screen.split(separator: "\n", omittingEmptySubsequences: false).suffix(lines).joined(separator: "\n")
    }

    /// Claude Code's review of a form's answers.
    static let reviewTokens = ["Review your answers", "Submit answers"]

    /// Claude Code shows the picker for `question`, still on its first question with the cursor on
    /// the first option: what the keys of `pickerActions` start from. Its footer says "Enter to
    /// select" on a single-choice question and, from 2.1.340, "Space to toggle" (no Enter) on a
    /// multi-select one; 2.1.346 writes them in lower case.
    static func pickerIsReady(_ screen: String, for question: DeckClaudePendingQuestion) -> Bool {
        let flat = squeezed(bottom(of: screen))
        // The footer's case changed in 2.1.346 ("space to toggle · esc to cancel"): compare it
        // without case.
        let footer = flat.lowercased()
        guard footer.contains("entertoselect") || footer.contains("spacetotoggle") || footer.contains("entertoconfirm"),
              footer.contains("esctocancel"),
              let first = question.questions.first else { return false }
        return flat.contains(screenKey(first.question)) && flat.contains("❯1.")
    }

    static func screenShows(_ tokens: [String], in screen: String) -> Bool {
        let flat = squeezed(bottom(of: screen))
        return tokens.contains { !$0.isEmpty && flat.contains(squeezed($0)) }
    }

    // MARK: Answering in the terminal

    public enum DeliveryFailure: LocalizedError, Equatable {
        case alreadyAnswered
        case pickerNotShown

        public var errorDescription: String? {
            switch self {
            case .alreadyAnswered: return "这个问题已经在终端里回答了"
            case .pickerNotShown: return "终端里没有停在这个问题上（可能已经在终端里选过），请在终端里回答"
            }
        }
    }

    /// Types `answer` into Claude Code's picker. Nothing is sent unless the question is still the
    /// one waiting (`stillPending`, read again from the log) and the screen shows its picker as
    /// the keys expect it; an answer given in the terminal meanwhile is not answered twice.
    static func deliver(
        _ answer: DeckClaudeQuestionAnswer,
        to question: DeckClaudePendingQuestion,
        driver: DeckStore.ClaudeTerminalDriver,
        stillPending: @Sendable () async -> Bool,
        pause: @Sendable (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0 * 1_000_000) }
    ) async throws {
        guard await stillPending() else { throw DeliveryFailure.alreadyAnswered }
        var ready = false
        for attempt in 0..<12 {
            if attempt > 0 { await pause(150) }
            if pickerIsReady(await driver.screen(), for: question) {
                ready = true
                break
            }
        }
        guard ready else { throw DeliveryFailure.pickerNotShown }
        // Checked again right before the first key: the log may have changed while the screen was read.
        guard await stillPending() else { throw DeliveryFailure.alreadyAnswered }

        for action in DeckClaudePickerAction.submittingText(pickerActions(for: question, answer: answer)) {
            switch action {
            case .key("space"):
                try await driver.raw(" ")
                await pause(60)
            case .key(let name):
                try await driver.key(name)
                await pause(name == "enter" ? 220 : 60)
            case .submitText(let text):
                try await driver.typeAndSubmit(text)
                await pause(220)
            case .text(let text):
                try await driver.raw(text)
                await pause(180)
            case .waitForScreen(let tokens):
                for attempt in 0..<20 {
                    if attempt > 0 { await pause(100) }
                    if screenShows(tokens, in: await driver.screen()) { break }
                }
            case .enterIfScreenShows(let tokens):
                for attempt in 0..<12 {
                    if attempt > 0 { await pause(100) }
                    if screenShows(tokens, in: await driver.screen()) {
                        try await driver.key("enter")
                        await pause(220)
                        break
                    }
                }
            }
        }
    }
}
