import Foundation
import FugueCodingAgents
import FugueControlProtocol

/// Coding CLI whose live terminal question picker Fugue can drive when an answer is submitted in Feishu.
enum AgentPickerKind: String, Equatable, Sendable {
    case claude
    case agy
    case codex

    static func resolve(rawAgent: String) -> AgentPickerKind {
        switch rawAgent.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "claude", "claude-code": return .claude
        case "agy", "antigravity": return .agy
        case "codex": return .codex
        default: return .claude
        }
    }
}

/// Deterministic terminal action emitted when answering a live TUI question picker from Feishu.
enum AgentPickerAction: Equatable, Sendable {
    case key(String)
    case text(String, submit: Bool)
    case waitForScreen([String], timeoutMs: Int)
}

/// Manages simultaneous dual-surface interactive agent questions across Claude Code (`AskUserQuestion`),
/// Antigravity (`ask_question`), and Codex (`request_user_input`).
///
/// Design invariants:
/// - Both the native terminal picker and the Feishu interactive card appear simultaneously; whichever
///   surface submits first wins and automatically settles the other surface.
/// - Answering in Feishu immediately settles the card and drives the live terminal picker via
///   per-agent PTY keystrokes (`computePickerActions`).
/// - Answering or cancelling in the terminal (`PostToolUse` / `PostToolUseFailure` for Claude & Agy,
///   rollout `function_call_output` for Codex, or `Stop` fallback) automatically updates the Feishu card.
@MainActor
final class FeishuBridgeAskCoordinator {
    struct Environment {
        let preferences: () -> FeishuBridgePreferences
        let deliverKey: (TerminalPane, String) -> Void
        let deliverText: (TerminalPane, String, Bool) -> Void
        let viewportText: (TerminalPane) -> String
        let scheduleDelayedSync: (UUID) -> Void
    }

    struct PendingAsk {
        let askID: String
        let paneID: UUID
        let pickerKind: AgentPickerKind
        let callID: String?
        let agentName: String
        let workspaceName: String
        let tabTitle: String
        let questions: [AgentAskQuestion]
        var cardMessageID: String?
    }

    private let topicStore: FeishuTopicStore
    private let syncEngine: FeishuBridgeSyncEngine
    private let messaging: FeishuBridgeMessaging
    private let env: Environment

    private(set) var activeAsksByID: [String: PendingAsk] = [:]
    private(set) var activeAskIDByPane: [UUID: String] = [:]
    private(set) var activeAskIDByCardMessageID: [String: String] = [:]
    private var seenCodexCallIDsByPane: [UUID: Set<String>] = [:]
    /// Call IDs already answered in Feishu so the subsequent terminal `PostToolUse` (after our
    /// keystrokes submit the picker) does not overwrite the Feishu card with "Answered in Terminal".
    private var feishuSettledCallIDsByPane: [UUID: Set<String>] = [:]
    /// Tracks active pre-keystroke deliveries so an early terminal close can abort before typing.
    private var preKeystrokeDeliveryByPane: [UUID: (askID: String, callID: String?)] = [:]
    private var cancelledDeliveryIDs: Set<String> = []

    /// Pacing delays for TUI keystroke replay; overridable to `0` in unit tests.
    var keystrokeDelaySeconds: TimeInterval = 0.055
    var interQuestionDelaySeconds: TimeInterval = 0.18
    var screenPollIntervalSeconds: TimeInterval = 0.06
    var sleepProvider: ((TimeInterval) async -> Void)?

    init(
        topicStore: FeishuTopicStore,
        syncEngine: FeishuBridgeSyncEngine,
        messaging: FeishuBridgeMessaging,
        environment: Environment
    ) {
        self.topicStore = topicStore
        self.syncEngine = syncEngine
        self.messaging = messaging
        self.env = environment
    }

    func hasActiveAsk(for paneID: UUID) -> Bool {
        activeAskIDByPane[paneID] != nil
    }

    // MARK: - Non-Blocking Hook Asks (Claude Code / Antigravity)

    func handleIncomingHookOpen(
        paneID: UUID,
        agent: String,
        hookEventName: String,
        callID: String?,
        questions: [AgentAskQuestion]
    ) {
        let prefs = env.preferences()
        guard prefs.enabled,
              prefs.isConfigured,
              prefs.allowInboundControl,
              let binding = topicStore.binding(for: paneID),
              let (model, pane) = syncEngine.locatePane(paneID),
              !pane.isClosed,
              pane.exited == nil,
              !questions.isEmpty else {
            return
        }

        let cleanCallID = callID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedCallID = (cleanCallID?.isEmpty == false) ? cleanCallID : nil

        if let normalizedCallID,
           let existingID = activeAskIDByPane[paneID],
           let existing = activeAsksByID[existingID],
           existing.callID == normalizedCallID {
            return
        }

        if let existingID = activeAskIDByPane[paneID] {
            settleAsk(askID: existingID, resolution: .answeredInTerminal(summary: nil))
        }

        let askID = UUID().uuidString.lowercased()
        let pickerKind = AgentPickerKind.resolve(rawAgent: agent)
        let tab = model.tabs.first { $0.paneIDs.contains(pane.id) }
        let tabTitle = tab?.label ?? (pane.title.isEmpty ? model.workspaceName : pane.title)
        let agentName = Self.displayAgentName(for: agent, fallbackPane: pane)
        let mentionOpenID = binding.notifyOpenID ?? (prefs.trimmedOwnerOpenID.isEmpty ? nil : prefs.trimmedOwnerOpenID)

        let pending = PendingAsk(
            askID: askID,
            paneID: paneID,
            pickerKind: pickerKind,
            callID: normalizedCallID,
            agentName: agentName,
            workspaceName: model.workspaceName,
            tabTitle: tabTitle,
            questions: questions,
            cardMessageID: nil
        )
        openAndPostCard(pending, binding: binding, mentionOpenID: mentionOpenID)
    }

    func handleIncomingHookClose(
        paneID: UUID,
        agent: String,
        callID: String?,
        failed: Bool,
        summary: String?
    ) {
        let cleanCallID = callID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedCallID = (cleanCallID?.isEmpty == false) ? cleanCallID : nil

        // If a Feishu-triggered TUI drive hasn't started sending keys yet, abort it cleanly.
        if let pendingDrive = preKeystrokeDeliveryByPane[paneID],
           normalizedCallID == nil || pendingDrive.callID == nil || pendingDrive.callID == normalizedCallID {
            cancelledDeliveryIDs.insert(pendingDrive.askID)
            preKeystrokeDeliveryByPane.removeValue(forKey: paneID)
        }

        // Ignore the expected PostToolUse produced right after Feishu drove the terminal picker.
        if let normalizedCallID,
           var settled = feishuSettledCallIDsByPane[paneID],
           settled.remove(normalizedCallID) != nil {
            if settled.isEmpty {
                feishuSettledCallIDsByPane.removeValue(forKey: paneID)
            } else {
                feishuSettledCallIDsByPane[paneID] = settled
            }
            return
        }

        guard let askID = activeAskIDByPane[paneID],
              let active = activeAsksByID[askID],
              active.pickerKind != .codex else {
            return
        }
        if let normalizedCallID, let activeCallID = active.callID, activeCallID != normalizedCallID {
            return
        }

        let resolution: FeishuAskCardResolution = failed
            ? .cancelled(reason: nil)
            : .answeredInTerminal(summary: summary)
        settleAsk(askID: askID, resolution: resolution)
    }

    func handleAgentTurnStopped(paneID: UUID) {
        guard let askID = activeAskIDByPane[paneID],
              let active = activeAsksByID[askID],
              active.pickerKind != .codex else {
            return
        }
        settleAsk(askID: askID, resolution: .answeredInTerminal(summary: nil))
    }

    // MARK: - Codex Rollout Asks (`request_user_input`)

    func reconcileCodexPendingUserInput(
        pane: TerminalPane,
        binding: FeishuTopicBinding,
        pending: AgentPendingUserInput?,
        workspaceName: String,
        tabTitle: String
    ) {
        let prefs = env.preferences()
        guard prefs.enabled, prefs.isConfigured, prefs.allowInboundControl else {
            if let existingID = activeAskIDByPane[pane.id],
               let existing = activeAsksByID[existingID],
               existing.pickerKind == .codex {
                settleAsk(askID: existingID, resolution: .cancelled(reason: nil))
            }
            return
        }

        guard let pending else {
            if let existingID = activeAskIDByPane[pane.id],
               let existing = activeAsksByID[existingID],
               existing.pickerKind == .codex {
                settleAsk(askID: existingID, resolution: .answeredInTerminal(summary: nil))
            }
            return
        }

        if let existingID = activeAskIDByPane[pane.id],
           let existing = activeAsksByID[existingID],
           existing.pickerKind == .codex,
           existing.callID == pending.callID {
            return
        }

        if seenCodexCallIDsByPane[pane.id]?.contains(pending.callID) == true {
            return
        }
        seenCodexCallIDsByPane[pane.id, default: []].insert(pending.callID)

        guard let questions = AgentAskAdapter.parseCodexRequestUserInput(argumentsJSON: pending.argumentsJSON),
              !questions.isEmpty else {
            return
        }

        if let existingID = activeAskIDByPane[pane.id] {
            settleAsk(askID: existingID, resolution: .answeredInTerminal(summary: nil))
        }

        let askID = UUID().uuidString.lowercased()
        let agentName = FeishuBridgeSyncEngine.resolveAgentDisplayName(for: pane)
        let mentionOpenID = binding.notifyOpenID ?? (prefs.trimmedOwnerOpenID.isEmpty ? nil : prefs.trimmedOwnerOpenID)

        let record = PendingAsk(
            askID: askID,
            paneID: pane.id,
            pickerKind: .codex,
            callID: pending.callID,
            agentName: agentName,
            workspaceName: workspaceName,
            tabTitle: tabTitle,
            questions: questions,
            cardMessageID: nil
        )
        openAndPostCard(record, binding: binding, mentionOpenID: mentionOpenID)
    }

    // MARK: - Feishu Card Action Handling

    func handleCardAction(_ action: FeishuInboundCardAction) async -> [String: Any]? {
        let op = action.value["op"] ?? ""
        let askID = (action.value["ask_id"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedID = !askID.isEmpty ? askID : (activeAskIDByCardMessageID[action.openMessageID] ?? "")
        guard !resolvedID.isEmpty, let ask = activeAsksByID[resolvedID] else {
            return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
                toastType: "warning",
                toastContent: L("This question is no longer active.")
            )
        }

        switch op {
        case "ask_passthrough":
            return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
                toastType: "info",
                toastContent: L("This question is already open in your Fugue terminal.")
            )

        case "ask_quick":
            guard let firstQ = ask.questions.first,
                  let rawIdx = action.value["opt_index"],
                  let optIdx = Int(rawIdx),
                  firstQ.options.indices.contains(optIdx) else {
                return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
                    toastType: "warning",
                    toastContent: L("Please select an option or enter an answer.")
                )
            }
            let selectedKey = firstQ.options[optIdx].key
            let answer = AgentAskAnswer(
                kind: .answered,
                answersByQuestion: [[selectedKey]],
                customAnswers: [nil]
            )
            return applyAnsweredAsk(ask, answer: answer, callbackMessageID: action.openMessageID)

        case "ask_submit":
            guard let answer = parseFormSubmission(formValue: action.formValue, questions: ask.questions) else {
                return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
                    toastType: "warning",
                    toastContent: L("Please select an option or enter an answer.")
                )
            }
            return applyAnsweredAsk(ask, answer: answer, callbackMessageID: action.openMessageID)

        default:
            return nil
        }
    }

    // MARK: - Feishu Text Reply Handling

    /// Consumes a non-slash text message from the owner if it directly replies to an open Ask card,
    /// or is sent in a pane's bound conversation while an Ask (single- or multi-question) whose
    /// questions accept custom/text input is awaiting an answer.
    @discardableResult
    func tryConsumeTextReply(_ msg: FeishuInboundMessage, trimmed: String, boundPaneID: UUID?) -> Bool {
        let cleanText = trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanText.isEmpty, !cleanText.hasPrefix("/") else { return false }

        let targetAskID: String?
        if let parentID = msg.parentID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !parentID.isEmpty,
           let matched = activeAskIDByCardMessageID[parentID] {
            targetAskID = matched
        } else if let boundPaneID,
                  let paneAskID = activeAskIDByPane[boundPaneID],
                  let paneAsk = activeAsksByID[paneAskID],
                  !paneAsk.questions.isEmpty,
                  paneAsk.questions.allSatisfy({ $0.isTextOnly || $0.allowCustomInput }) {
            targetAskID = paneAskID
        } else {
            targetAskID = nil
        }

        guard let askID = targetAskID, let ask = activeAsksByID[askID] else { return false }

        let customAnswers: [String?] = ask.questions.count == 1
            ? [cleanText]
            : Array(repeating: nil, count: ask.questions.count)
        let answer = AgentAskAnswer(
            kind: .answered,
            answersByQuestion: Array(repeating: [], count: ask.questions.count),
            customAnswers: customAnswers,
            freeformReply: cleanText
        )
        _ = applyAnsweredAsk(ask, answer: answer, callbackMessageID: nil)
        return true
    }

    // MARK: - Lifecycle Cleanup

    func handlePaneClearedOrClosed(_ paneID: UUID) {
        seenCodexCallIDsByPane.removeValue(forKey: paneID)
        feishuSettledCallIDsByPane.removeValue(forKey: paneID)
        if let pendingDrive = preKeystrokeDeliveryByPane.removeValue(forKey: paneID) {
            cancelledDeliveryIDs.insert(pendingDrive.askID)
        }
        guard let askID = activeAskIDByPane[paneID] else { return }
        settleAsk(askID: askID, resolution: .cancelled(reason: nil))
    }

    func resetAll() {
        let allIDs = Array(activeAsksByID.keys)
        for askID in allIDs {
            settleAsk(askID: askID, resolution: .cancelled(reason: nil))
        }
        seenCodexCallIDsByPane.removeAll()
        feishuSettledCallIDsByPane.removeAll()
        preKeystrokeDeliveryByPane.removeAll()
        cancelledDeliveryIDs.removeAll()
    }

    // MARK: - Form Parsing & Unified TUI Keystroke Bridge

    func parseFormSubmission(
        formValue: [String: String],
        questions: [AgentAskQuestion]
    ) -> AgentAskAnswer? {
        var answersByQuestion: [[String]] = []
        var customAnswers: [String?] = []
        var hasAnyAnswer = false

        for (qi, q) in questions.enumerated() {
            let customRaw = (formValue["custom_\(qi)"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let custom: String? = customRaw.isEmpty ? nil : customRaw

            var pickedKeys: [String] = []
            if q.multiSelect {
                for (oi, opt) in q.options.enumerated() {
                    let raw = (formValue["opt_\(qi)_\(oi)"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if raw == "1" || raw == "true" || raw == "yes" {
                        pickedKeys.append(opt.key)
                    }
                }
            } else if !q.isTextOnly, !q.options.isEmpty {
                let rawPick = (formValue["pick_\(qi)"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !rawPick.isEmpty {
                    if let idx = Int(rawPick), q.options.indices.contains(idx) {
                        pickedKeys = [q.options[idx].key]
                    } else if let matched = q.options.first(where: { $0.key == rawPick || $0.label == rawPick }) {
                        pickedKeys = [matched.key]
                    }
                }
            }

            if custom != nil || !pickedKeys.isEmpty {
                hasAnyAnswer = true
            } else if questions.count > 1 && !q.multiSelect {
                // In multi-question batches, require an answer for every single-choice/text question.
                return nil
            }

            answersByQuestion.append(pickedKeys)
            customAnswers.append(custom)
        }

        guard hasAnyAnswer else { return nil }
        return AgentAskAnswer(
            kind: .answered,
            answersByQuestion: answersByQuestion,
            customAnswers: customAnswers
        )
    }

    /// Translates an `AgentAskAnswer` into deterministic TUI keystroke/text/screen-wait actions
    /// for Claude Code (`AskUserQuestion`), Antigravity (`ask_question`), or Codex (`request_user_input`).
    nonisolated static func computePickerActions(
        kind: AgentPickerKind,
        questions: [AgentAskQuestion],
        answer: AgentAskAnswer
    ) -> [AgentPickerAction] {
        switch kind {
        case .codex:
            return computeCodexPickerActions(questions: questions, answer: answer)
        case .claude:
            return computeClaudePickerActions(questions: questions, answer: answer)
        case .agy:
            return computeAgyPickerActions(questions: questions, answer: answer)
        }
    }

    /// Codex `request_user_input`: 1 question per screen, 0-indexed rows with custom row at `optionCount`.
    nonisolated static func computeCodexPickerActions(
        questions: [AgentAskQuestion],
        answer: AgentAskAnswer
    ) -> [AgentPickerAction] {
        var actions: [AgentPickerAction] = []
        for (qi, q) in questions.enumerated() {
            let custom = normalizedCustomAnswer(for: answer, at: qi)
            let selectedKeys = answer.answersByQuestion.indices.contains(qi) ? answer.answersByQuestion[qi] : []

            if q.isTextOnly || q.options.isEmpty {
                let text = custom ?? normalizedPickerInputText(answer.freeformReply) ?? ""
                actions.append(.text(text, submit: true))
                continue
            }

            if let custom, q.allowCustomInput {
                for _ in 0..<q.options.count { actions.append(.key("down")) }
                actions.append(.text(custom, submit: true))
                continue
            }

            if selectedKeys.isEmpty,
               q.allowCustomInput,
               let fallbackText = normalizedPickerInputText(answer.freeformReply) {
                for _ in 0..<q.options.count { actions.append(.key("down")) }
                actions.append(.text(fallbackText, submit: true))
                continue
            }

            if q.multiSelect {
                let indices = selectedKeys
                    .compactMap { key in q.options.firstIndex(where: { $0.key == key }) }
                    .sorted()
                var cursor = 0
                for idx in indices {
                    if idx > cursor {
                        for _ in cursor..<idx { actions.append(.key("down")) }
                    }
                    actions.append(.key("space"))
                    cursor = idx
                }
                actions.append(.key("enter"))
            } else {
                let targetIdx = selectedKeys.first.flatMap { key in q.options.firstIndex(where: { $0.key == key }) } ?? 0
                for _ in 0..<targetIdx { actions.append(.key("down")) }
                actions.append(.key("enter"))
            }
        }
        return actions
    }

    /// Claude Code `AskUserQuestion` (Ink picker):
    /// - Single-select: `Down`×idx + `Enter` (auto-advances; single question submits directly).
    /// - Multi-select: `Down` + `Space` for each selected option, then `Down` to `"Next"` (`optionCount + 1`) + `Enter`.
    /// - Custom text (`"Type something."` at row `optionCount`): `Down`×optionCount + type text + `Enter`.
    /// - Multi-question (`questions.count > 1`): waits for `"Review your answers"` / `"Submit answers"`, then sends `Enter`.
    nonisolated static func computeClaudePickerActions(
        questions: [AgentAskQuestion],
        answer: AgentAskAnswer
    ) -> [AgentPickerAction] {
        guard !questions.isEmpty else { return [] }
        var actions: [AgentPickerAction] = [
            .waitForScreen(["Type something", "Enter to select", "Esc to cancel", "Submit answers"], timeoutMs: 2_500),
        ]

        for (qi, q) in questions.enumerated() {
            let custom = normalizedCustomAnswer(for: answer, at: qi)
            let selectedKeys = answer.answersByQuestion.indices.contains(qi) ? answer.answersByQuestion[qi] : []

            if q.isTextOnly || q.options.isEmpty {
                let text = custom ?? normalizedPickerInputText(answer.freeformReply) ?? ""
                actions.append(.text(text, submit: true))
                continue
            }

            if q.multiSelect {
                let indices = selectedKeys
                    .compactMap { key in q.options.firstIndex(where: { $0.key == key }) }
                    .sorted()
                var cursor = 0
                for idx in indices {
                    if idx > cursor {
                        for _ in cursor..<idx { actions.append(.key("down")) }
                    }
                    actions.append(.key("space"))
                    cursor = idx
                }
                if let custom, q.allowCustomInput {
                    let customRow = q.options.count
                    if customRow > cursor {
                        for _ in cursor..<customRow { actions.append(.key("down")) }
                    }
                    actions.append(.text(custom, submit: true))
                    cursor = customRow
                } else if indices.isEmpty,
                          q.allowCustomInput,
                          let fallback = normalizedPickerInputText(answer.freeformReply) {
                    let customRow = q.options.count
                    for _ in 0..<customRow { actions.append(.key("down")) }
                    actions.append(.text(fallback, submit: true))
                    cursor = customRow
                }
                // Row layout in Claude multi-select: options 0..<N, "Type something." = N, "Next" = N + 1.
                let nextRow = q.options.count + 1
                if nextRow > cursor {
                    for _ in cursor..<nextRow { actions.append(.key("down")) }
                }
                actions.append(.key("enter"))
            } else {
                if let custom, q.allowCustomInput {
                    for _ in 0..<q.options.count { actions.append(.key("down")) }
                    actions.append(.text(custom, submit: true))
                } else if selectedKeys.isEmpty,
                          q.allowCustomInput,
                          let fallback = normalizedPickerInputText(answer.freeformReply) {
                    for _ in 0..<q.options.count { actions.append(.key("down")) }
                    actions.append(.text(fallback, submit: true))
                } else {
                    let targetIdx = selectedKeys.first.flatMap { key in q.options.firstIndex(where: { $0.key == key }) } ?? 0
                    for _ in 0..<targetIdx { actions.append(.key("down")) }
                    actions.append(.key("enter"))
                }
            }
        }

        if questions.count > 1 {
            actions.append(.waitForScreen(["Review your answers", "Submit answers"], timeoutMs: 3_000))
            actions.append(.key("enter"))
        }
        return actions
    }

    /// Antigravity (`agy`) `ask_question` (BubbleTea picker):
    /// - Numbered options `0..<N` followed by `"Write-in..."` at row `N`.
    /// - Single-select: `Down`×idx + `Enter` (advances to next question or submits on last).
    /// - Multi-select: `Down` + `Space` for each selected checkbox, then `Enter` to confirm/advance.
    /// - Custom write-in: `Down`×N + `Enter` to activate write-in input + type text + `Enter`.
    nonisolated static func computeAgyPickerActions(
        questions: [AgentAskQuestion],
        answer: AgentAskAnswer
    ) -> [AgentPickerAction] {
        guard !questions.isEmpty else { return [] }
        var actions: [AgentPickerAction] = [
            .waitForScreen(["Write-in", "Question ", "1. "], timeoutMs: 2_500),
        ]

        for (qi, q) in questions.enumerated() {
            let custom = normalizedCustomAnswer(for: answer, at: qi)
            let selectedKeys = answer.answersByQuestion.indices.contains(qi) ? answer.answersByQuestion[qi] : []

            if q.isTextOnly || q.options.isEmpty {
                let text = custom ?? normalizedPickerInputText(answer.freeformReply) ?? ""
                actions.append(.text(text, submit: true))
                continue
            }

            if let custom, q.allowCustomInput {
                for _ in 0..<q.options.count { actions.append(.key("down")) }
                actions.append(.key("enter"))
                actions.append(.text(custom, submit: true))
                continue
            }

            if selectedKeys.isEmpty,
               q.allowCustomInput,
               let fallback = normalizedPickerInputText(answer.freeformReply) {
                for _ in 0..<q.options.count { actions.append(.key("down")) }
                actions.append(.key("enter"))
                actions.append(.text(fallback, submit: true))
                continue
            }

            if q.multiSelect {
                let indices = selectedKeys
                    .compactMap { key in q.options.firstIndex(where: { $0.key == key }) }
                    .sorted()
                var cursor = 0
                for idx in indices {
                    if idx > cursor {
                        for _ in cursor..<idx { actions.append(.key("down")) }
                    }
                    actions.append(.key("space"))
                    cursor = idx
                }
                actions.append(.key("enter"))
            } else {
                let targetIdx = selectedKeys.first.flatMap { key in q.options.firstIndex(where: { $0.key == key }) } ?? 0
                for _ in 0..<targetIdx { actions.append(.key("down")) }
                actions.append(.key("enter"))
            }
        }
        return actions
    }

    private nonisolated static func normalizedCustomAnswer(for answer: AgentAskAnswer, at index: Int) -> String? {
        guard answer.customAnswers.indices.contains(index) else {
            return nil
        }
        return normalizedPickerInputText(answer.customAnswers[index])
    }

    /// Collapses multi-line text into a single line for TUI picker custom-input rows so embedded
    /// `\r` or `\n` characters never fire premature Enter submissions mid-question.
    private nonisolated static func normalizedPickerInputText(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let lines = raw
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return nil }
        return lines.joined(separator: " ; ")
    }

    // MARK: - Internal Card Posting, Settlement & TUI Delivery

    private func openAndPostCard(
        _ pending: PendingAsk,
        binding: FeishuTopicBinding,
        mentionOpenID: String?
    ) {
        let askID = pending.askID
        activeAsksByID[askID] = pending
        activeAskIDByPane[pending.paneID] = askID

        Task { @MainActor [weak self] in
            guard let self else { return }
            if pending.pickerKind == .codex {
                // Codex invokes `reconcileCodexPendingUserInput` from inside `syncPaneInternal`;
                // wait for that pass to finish updating/creating the pre-question streaming card
                // so the Ask Card always lands below it.
                await self.syncEngine.waitForInFlightSyncBeforeAskCard(paneID: pending.paneID)
            } else {
                // Hook-based asks (`PreToolUse` from Claude Code / Antigravity) arrive out-of-band.
                // Flush pending pre-question streaming content in place first (with `hasActiveAsk`
                // already armed so `syncPaneInternal` never reposts over the Ask Card).
                await self.syncEngine.flushBeforeAskCard(paneID: pending.paneID)
            }
            guard self.activeAsksByID[askID] != nil else { return }
            guard let latestBinding = self.topicStore.binding(for: pending.paneID) else {
                self.removeAsk(askID: askID)
                return
            }
            guard let cardData = try? FeishuAskCardBuilder.buildPendingCardData(
                askID: askID,
                agentName: pending.agentName,
                workspaceName: pending.workspaceName,
                tabTitle: pending.tabTitle,
                questions: pending.questions,
                mentionOpenID: mentionOpenID
            ) else {
                self.removeAsk(askID: askID)
                return
            }

            let messageID = await self.syncEngine.sendSessionCardWithRetry(for: latestBinding, cardData: cardData)
            guard var live = self.activeAsksByID[askID] else {
                if let messageID {
                    self.patchCardBestEffort(
                        messageID: messageID,
                        agentName: pending.agentName,
                        workspaceName: pending.workspaceName,
                        tabTitle: pending.tabTitle,
                        questions: pending.questions,
                        resolution: .answeredInTerminal(summary: nil)
                    )
                }
                return
            }
            guard let messageID, !messageID.isEmpty else {
                self.removeAsk(askID: askID)
                return
            }
            live.cardMessageID = messageID
            self.activeAsksByID[askID] = live
            self.activeAskIDByCardMessageID[messageID] = askID
        }
    }

    private func applyAnsweredAsk(
        _ ask: PendingAsk,
        answer: AgentAskAnswer,
        callbackMessageID: String?
    ) -> [String: Any] {
        if let callID = ask.callID {
            feishuSettledCallIDsByPane[ask.paneID, default: []].insert(callID)
        }
        let resolvedCard = settleAskAndBuildCard(
            askID: ask.askID,
            resolution: .answeredInFeishu(answer),
            skipPatchForMessageID: callbackMessageID
        )

        Task { @MainActor [weak self] in
            await self?.deliverTUIPickerAnswer(ask: ask, answer: answer)
        }

        return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
            toastType: "success",
            toastContent: L("Answer submitted."),
            cardObject: resolvedCard
        )
    }

    private func deliverTUIPickerAnswer(
        ask: PendingAsk,
        answer: AgentAskAnswer
    ) async {
        guard let (_, pane) = syncEngine.locatePane(ask.paneID), !pane.isClosed, pane.exited == nil else {
            return
        }
        let actions = Self.computePickerActions(
            kind: ask.pickerKind,
            questions: ask.questions,
            answer: answer
        )
        preKeystrokeDeliveryByPane[ask.paneID] = (askID: ask.askID, callID: ask.callID)
        defer {
            if preKeystrokeDeliveryByPane[ask.paneID]?.askID == ask.askID {
                preKeystrokeDeliveryByPane.removeValue(forKey: ask.paneID)
            }
            cancelledDeliveryIDs.remove(ask.askID)
        }

        var sentAnyKey = false
        for action in actions {
            guard !pane.isClosed, pane.exited == nil else { return }
            if !sentAnyKey, cancelledDeliveryIDs.contains(ask.askID) {
                return
            }
            switch action {
            case .waitForScreen(let tokens, let timeoutMs):
                await waitForViewportTokens(tokens, in: pane, askID: ask.askID, sentAnyKey: sentAnyKey, timeoutMs: timeoutMs)
            case .key(let keySpec):
                if !sentAnyKey {
                    sentAnyKey = true
                    if preKeystrokeDeliveryByPane[ask.paneID]?.askID == ask.askID {
                        preKeystrokeDeliveryByPane.removeValue(forKey: ask.paneID)
                    }
                }
                env.deliverKey(pane, keySpec)
                let delay = (keySpec == "enter") ? interQuestionDelaySeconds : keystrokeDelaySeconds
                if delay > 0 { await sleep(delay) }
            case .text(let text, let submit):
                if !sentAnyKey {
                    sentAnyKey = true
                    if preKeystrokeDeliveryByPane[ask.paneID]?.askID == ask.askID {
                        preKeystrokeDeliveryByPane.removeValue(forKey: ask.paneID)
                    }
                }
                env.deliverText(pane, text, submit)
                if interQuestionDelaySeconds > 0 {
                    // `deliverText(submit: true)` schedules Enter at +0.12s; wait comfortably past it
                    // so the TUI finishes transitioning to the next question before further keys arrive.
                    let delay = submit ? max(interQuestionDelaySeconds + 0.16, 0.34) : interQuestionDelaySeconds
                    await sleep(delay)
                }
            }
        }
        env.scheduleDelayedSync(ask.paneID)
    }

    private func waitForViewportTokens(
        _ tokens: [String],
        in pane: TerminalPane,
        askID: String,
        sentAnyKey: Bool,
        timeoutMs: Int
    ) async {
        guard !tokens.isEmpty, timeoutMs > 0 else { return }
        let loweredTokens = tokens.map { $0.lowercased() }
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        while true {
            guard !pane.isClosed, pane.exited == nil else { return }
            if !sentAnyKey, cancelledDeliveryIDs.contains(askID) { return }
            let screen = env.viewportText(pane).lowercased()
            if loweredTokens.contains(where: { screen.contains($0) }) {
                return
            }
            if screenPollIntervalSeconds <= 0 || Date() >= deadline {
                return
            }
            await sleep(screenPollIntervalSeconds)
        }
    }

    private func settleAsk(
        askID: String,
        resolution: FeishuAskCardResolution
    ) {
        _ = settleAskAndBuildCard(
            askID: askID,
            resolution: resolution,
            skipPatchForMessageID: nil
        )
    }

    private func settleAskAndBuildCard(
        askID: String,
        resolution: FeishuAskCardResolution,
        skipPatchForMessageID: String?
    ) -> [String: Any]? {
        guard let removed = removeAsk(askID: askID) else { return nil }

        let resolvedCard = FeishuAskCardBuilder.buildResolvedCardObject(
            agentName: removed.agentName,
            workspaceName: removed.workspaceName,
            tabTitle: removed.tabTitle,
            questions: removed.questions,
            resolution: resolution
        )

        if let messageID = removed.cardMessageID,
           !messageID.isEmpty,
           messageID != skipPatchForMessageID {
            patchCardBestEffort(
                messageID: messageID,
                agentName: removed.agentName,
                workspaceName: removed.workspaceName,
                tabTitle: removed.tabTitle,
                questions: removed.questions,
                resolution: resolution
            )
        }
        return resolvedCard
    }

    @discardableResult
    private func removeAsk(askID: String) -> PendingAsk? {
        guard let removed = activeAsksByID.removeValue(forKey: askID) else { return nil }
        if activeAskIDByPane[removed.paneID] == askID {
            activeAskIDByPane.removeValue(forKey: removed.paneID)
        }
        if let msgID = removed.cardMessageID, activeAskIDByCardMessageID[msgID] == askID {
            activeAskIDByCardMessageID.removeValue(forKey: msgID)
        }
        return removed
    }

    private func patchCardBestEffort(
        messageID: String,
        agentName: String,
        workspaceName: String,
        tabTitle: String,
        questions: [AgentAskQuestion],
        resolution: FeishuAskCardResolution
    ) {
        guard let cardData = try? FeishuAskCardBuilder.buildResolvedCardData(
            agentName: agentName,
            workspaceName: workspaceName,
            tabTitle: tabTitle,
            questions: questions,
            resolution: resolution
        ) else {
            return
        }
        let prefs = env.preferences()
        Task { @MainActor [messaging] in
            try? await messaging.patchCard(messageID: messageID, cardData: cardData, preferences: prefs)
        }
    }

    private func sleep(_ seconds: TimeInterval) async {
        guard seconds > 0 else { return }
        if let sleepProvider {
            await sleepProvider(seconds)
        } else {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        }
    }

    private static func displayAgentName(for rawAgent: String, fallbackPane: TerminalPane) -> String {
        switch rawAgent.lowercased() {
        case "claude": return CodingAgent.claude.label
        case "agy": return CodingAgent.agy.label
        case "codex": return CodingAgent.codex.label
        default: return FeishuBridgeSyncEngine.resolveAgentDisplayName(for: fallbackPane)
        }
    }
}
