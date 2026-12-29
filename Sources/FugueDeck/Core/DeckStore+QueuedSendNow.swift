import Foundation

/// What 立即发送 under a prompt waiting behind the agent's step ("排队中") does, by agent.
///
/// Each agent has its own "send it now", and the tab's server does what the user would do in the
/// terminal (`DeckStore+AgentQueue`), or Deck itself where the server is older:
///
/// - **Claude Code** queues a prompt typed during its turn, and says at its input box which key
///   sends the whole queue at once, cutting the running turn short: "Press up to edit queued
///   messages, Enter to send them now" (2.1.345 to 2.1.347), "Queued · ctrl+enter to send now"
///   (2.1.358, where Enter does nothing). Pressed on the empty box, once the screen shows that
///   line. ↑ (编辑) takes the same whole queue back, so both say how many go.
/// - **Antigravity** has Alt+M for its whole queue, and ↑ as well: through the server only.
/// - **Cursor CLI** shows its queue in a `follow-ups` box; with its prompt bar empty the box
///   says "enter send now" (or "enter interrupt and send", "enter steer"), and Enter sends the
///   first follow-up, stopping or steering the running turn (cursor-agent 2026.12.14,
///   `onSendQueuedNow`). Only the first one can go now.
/// - **Codex and TRAE** take a prompt that arrives during their turn into that turn at once
///   (`turn/steer` on the server's app-server; Enter steers in their TUI): the agent reads it at
///   its next step, so there is nothing to hurry. A prompt Deck handed to their own queue waits
///   for the turn's end instead, and an interrupted turn leaves it there: then 立即发送 is Enter
///   on their empty input box, which Deck also does by itself (`DeckStore+QueueAfterInterrupt`).
/// - The others have no way Deck knows of; Deck cannot read a terminal on another host.
public enum DeckSendNowOffer: Hashable, Sendable {
    /// Claude Code's or Antigravity's key for it: all `count` queued prompts go now.
    case wholeQueue(count: Int)
    /// Enter in Cursor CLI's empty prompt bar: its first follow-up goes now.
    case cursorFirstFollowUp
    /// Enter in Codex's / TRAE's empty input box: the prompt an interrupted turn left in their
    /// queue goes now.
    case agentQueueAfterInterrupt
    /// Not for this prompt, and why (the button's tooltip).
    case unavailable(String)

    public var isAvailable: Bool {
        if case .unavailable = self { return false }
        return true
    }
}

/// The two buttons a queued prompt's bubble shows besides 复制.
public struct DeckQueuedPromptButtons: Hashable, Sendable {
    /// Why 编辑 is greyed out; nil when the prompt has a `DeckPromptEditOffer`.
    public var editRefusal: String?
    public var sendNow: DeckSendNowOffer
    /// The agent's turn was interrupted and the prompt is still in its queue: the bubble says so.
    public var interrupted = false
}

extension DeckStore {
    static func sendNowTooLateMessage(agent: String) -> String {
        "已发出：\(agent) 已经收到这条消息"
    }

    /// How long the agent may take to show its queue went (its queue line or box gone).
    nonisolated(unsafe) static var sendNowWait: TimeInterval = 2.0

    /// The buttons of each queued bubble of the selected tab, by its id: the prompts of `waiting`
    /// (its undelivered prompts) that wait behind the agent's step, and the turns of `turns` that
    /// the agent's own queue shows (Cursor's follow-ups). Cheap: asked on every rebuild of the
    /// conversation.
    public func queuedPromptButtons(threadKey: String, waiting: [DeckPendingPrompt], turns: [DeckTranscriptTurn],
                                    editOffers: [String: DeckPromptEditOffer]) -> [String: DeckQueuedPromptButtons] {
        let leftByInterrupt = Set(promptsLeftByInterrupt(threadKey: threadKey, waiting: waiting).map(\.id))
        let queuedPending = waiting.filter { DeckPendingPrompt.isQueuedTurnID($0.id) || leftByInterrupt.contains($0.id) }
        let queuedOnScreen = turns.filter { $0.kind == .user && $0.id.hasPrefix(DeckPendingPrompt.terminalQueuedIDPrefix) }
        guard threadKey == activeThreadKey, !queuedPending.isEmpty || !queuedOnScreen.isEmpty else { return [:] }
        let agent = activeThreadAgentName
        let preset = DeckAgentPreset.infer(fromAgentName: agent)
        let isCursor = preset == .cursor || activeTranscript?.source == "track_a_cursor"
        let inFlight = promptEditsInFlight.contains(threadKey)
        let readable = agentQueueCall(threadKey: threadKey) != nil || terminalInputTarget()?.threadKey == threadKey
        var buttons: [String: DeckQueuedPromptButtons] = [:]

        let agentQueued = agentQueuedPrompts(waiting)
        for prompt in queuedPending {
            if leftByInterrupt.contains(prompt.id) {
                let sendNow: DeckSendNowOffer
                if inFlight {
                    sendNow = .unavailable("Fugue Agents 正在操作 \(agent) 的终端")
                } else if !readable || activeTranscript?.pending_question != nil {
                    sendNow = .unavailable("读不到 \(agent) 的输入框，无法立即发送；请在终端里按 Enter")
                } else {
                    sendNow = .agentQueueAfterInterrupt
                }
                let editRefusal = editOffers[prompt.id] == nil ? "\(agent) 的排队消息请在它的终端里编辑" : nil
                buttons[prompt.id] = DeckQueuedPromptButtons(editRefusal: editRefusal, sendNow: sendNow, interrupted: true)
                continue
            }
            let sendNow: DeckSendNowOffer
            let editRefusal: String
            if inFlight {
                sendNow = .unavailable("Fugue Agents 正在操作 \(agent) 的终端")
                editRefusal = "Fugue Agents 正在操作 \(agent) 的终端"
            } else if heldPromptIDs.contains(prompt.id) {
                sendNow = .unavailable("这条消息在等 \(agent) 先切换模型，切换后立即发出")
                editRefusal = "这条消息无法取回编辑"
            } else if preset == .claude || preset == .agy && readable {
                if agentQueued.contains(where: { $0.id == prompt.id }), canPullBackQueuedPrompts(threadKey: threadKey) {
                    sendNow = .wholeQueue(count: agentQueued.count)
                } else {
                    sendNow = .unavailable("读不到 \(agent) 的输入框（远端主机上的终端），无法立即发送")
                }
                editRefusal = "读不到 \(agent) 的输入框（远端主机上的终端），无法取回编辑"
            } else if agentQueueDeliveries[threadKey]?.contains(Self.queueKey(prompt.text)) == true {
                sendNow = .unavailable("\(agent) 会在这一轮结束后处理这条消息，不支持立即发送")
                editRefusal = "\(agent) 的排队消息请在它的终端里编辑"
            } else if preset == .codex || preset == .trae {
                sendNow = .unavailable("\(agent) 运行中收到的消息已并入当前轮次，它的下一步就会处理，无需立即发送")
                editRefusal = "\(agent) 已把这条消息并入当前轮次，无法取回编辑"
            } else if isCursor {
                sendNow = .unavailable("这条消息还没出现在 Cursor 的队列里，稍等片刻再试")
                editRefusal = "Cursor 的排队消息请在它的终端里按 ↑ 编辑"
            } else {
                sendNow = .unavailable("\(agent) 不支持立即发送排队中的消息")
                editRefusal = "\(agent) 不支持取回已发出的消息，无法编辑"
            }
            buttons[prompt.id] = DeckQueuedPromptButtons(editRefusal: editOffers[prompt.id] == nil ? editRefusal : nil, sendNow: sendNow)
        }

        for (index, turn) in queuedOnScreen.enumerated() {
            let sendNow: DeckSendNowOffer
            if inFlight {
                sendNow = .unavailable("Fugue Agents 正在操作 \(agent) 的终端")
            } else if index > 0 {
                sendNow = .unavailable("\(agent) 只能立即发送排在最前的一条（同在终端里按 Enter）")
            } else if !readable {
                sendNow = .unavailable("读不到 \(agent) 的终端（远端主机上的终端），无法立即发送")
            } else {
                sendNow = .cursorFirstFollowUp
            }
            buttons[turn.id] = DeckQueuedPromptButtons(editRefusal: "\(agent) 的排队消息请在它的终端里按 ↑ 编辑", sendNow: sendNow)
        }
        return buttons
    }

    /// 立即发送 under the queued prompt `id` of the selected tab.
    public func sendQueuedPromptNow(id: String) {
        Task { await self.sendQueuedPromptNowNow(id: id) }
    }

    func sendQueuedPromptNowNow(id: String) async {
        guard let key = activeThreadKey, !promptEditsInFlight.contains(key) else { return }
        let agent = activeThreadAgentName
        if id.hasPrefix(DeckPendingPrompt.terminalQueuedIDPrefix) {
            promptEditsInFlight.insert(key)
            defer { promptEditsInFlight.remove(key) }
            if let call = agentQueueCall(threadKey: key) {
                let text = activeTranscript?.turns.first { $0.id == id }?.text ?? ""
                if await sendQueueNow(call, text: text, promptID: nil, threadKey: key, agent: agent) { showToast("已立即发送") }
                return
            }
            await sendFirstFollowUpNow(turnID: id, threadKey: key, agent: agent)
            return
        }
        let waiting = undeliveredPrompts(for: key, in: activeTranscript)
        guard waiting.contains(where: { $0.id == id }) else {
            showToast(Self.sendNowTooLateMessage(agent: agent))
            return
        }
        // Codex / TRAE: a prompt an interrupted turn left in their queue.
        if promptsLeftByInterrupt(threadKey: key, waiting: waiting).contains(where: { $0.id == id }) {
            promptEditsInFlight.insert(key)
            defer { promptEditsInFlight.remove(key) }
            if let call = agentQueueCall(threadKey: key), let prompt = waiting.first(where: { $0.id == id }) {
                guard await sendQueueNow(call, text: prompt.text, promptID: nil, threadKey: key, agent: agent) else { return }
                agentQueueDeliveries[key]?.remove(Self.queueKey(prompt.text))
                markSentNow([id], threadKey: key)
                showToast("已立即发送")
                return
            }
            await sendAgentQueueNow(promptID: id, threadKey: key, agent: agent, auto: false)
            return
        }
        guard !heldPromptIDs.contains(id), agentQueuedPrompts(waiting).contains(where: { $0.id == id }),
              canPullBackQueuedPrompts(threadKey: key) else {
            showToast("\(agent) 不支持立即发送这条消息")
            return
        }
        promptEditsInFlight.insert(key)
        defer { promptEditsInFlight.remove(key) }
        if let call = agentQueueCall(threadKey: key) {
            let queued = agentQueuedPrompts(waiting)
            guard await sendQueueNow(call, text: "", promptID: id, threadKey: key, agent: agent) else { return }
            markSentNow(queued.map(\.id), threadKey: key)
            showToast(queued.count > 1 ? "已立即发送排队中的 \(queued.count) 条消息" : "已立即发送")
            return
        }
        await sendClaudeQueueNow(promptID: id, threadKey: key, agent: agent)
    }

    // MARK: - Claude Code

    /// Claude Code's own line at its input box while prompts wait in its queue.
    nonisolated static func claudeShowsQueuedMessages(_ screen: String) -> Bool {
        let flat = screen.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return flat.contains("Press up to edit queued messages") || flat.contains("Enter to send them now") || claudeSendsOnCtrlEnter(screen)
    }

    nonisolated static func claudeSendsOnCtrlEnter(_ screen: String) -> Bool {
        screen.filter { !$0.isWhitespace }.lowercased().contains("ctrl+entertosendnow")
    }

    private func sendClaudeQueueNow(promptID: String, threadKey key: String, agent: String) async {
        let tooLate = Self.sendNowTooLateMessage(agent: agent)
        await letPromptReachQueue(promptID, threadKey: key)
        guard let (target, port) = terminalInputTarget(), target == key else {
            showToast("读不到 \(agent) 的输入框，无法立即发送")
            return
        }
        terminalInputPause = DeckTerminalInputPause(threadKey: key, until: Date().addingTimeInterval(Self.sendNowWait + 4))
        defer { if terminalInputPause?.threadKey == key { terminalInputPause = nil } }

        guard let box = await port.readBox() else {
            showToast("读不到 \(agent) 的输入框，无法立即发送")
            return
        }
        // Enter would send what is typed there instead, or with the queue.
        guard box.text.isEmpty else {
            showToast("\(agent) 的输入框里有未发送的内容，Enter 会把它一起发出，所以没有立即发送；请先在终端里清空")
            return
        }
        // Right before Enter: still waiting in the agent's queue, the agent still in its turn.
        let queued = agentQueuedPrompts(undeliveredPrompts(for: key, in: activeTranscript))
        guard queued.contains(where: { $0.id == promptID }), agentIsBusy(threadKey: key, transcript: activeTranscript) else {
            showToast(tooLate)
            return
        }
        guard let screen = await port.readScreen(), Self.claudeShowsQueuedMessages(screen) else {
            // No queue on its screen: it took the prompt already, or shows something else.
            showToast(tooLate)
            return
        }
        do {
            if Self.claudeSendsOnCtrlEnter(screen) { try await port.write("\u{1B}[13;5u") } else { try await port.pressKey("enter") }
        } catch {
            showToast("没能操作 \(agent) 的终端，无法立即发送")
            return
        }
        // The queue line goes once the queue went to the agent.
        let deadline = Date().addingTimeInterval(Self.sendNowWait)
        var sent = false
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: Self.promptEditPollNanoseconds)
            if let after = await port.readScreen(), !Self.claudeShowsQueuedMessages(after) {
                sent = true
                break
            }
        }
        guard sent else {
            showToast("\(agent) 没有立即发送，消息还在它的队列里")
            return
        }
        markSentNow(queued.map(\.id), threadKey: key)
        showToast(queued.count > 1 ? "已立即发送排队中的 \(queued.count) 条消息" : "已立即发送")
    }

    /// Prompts the agent was told to take now: no longer "排队中", and counted from now for
    /// `markPromptsQueuedAfterAll`.
    func markSentNow(_ ids: [String], threadKey key: String) {
        guard var pending = pendingPromptsByThread[key] else { return }
        let now = Set(ids)
        for index in pending.indices where now.contains(pending[index].id) {
            pending[index].id = "deck-pending-\(UUID().uuidString)"
            pending[index].sentAt = Date()
        }
        pendingPromptsByThread[key] = pending
        if let awaiting = sentPromptsAwaitingStart[key], now.contains(awaiting.promptID) {
            sentPromptsAwaitingStart.removeValue(forKey: key)
        }
    }

    // MARK: - Cursor CLI

    /// What Enter does to Cursor CLI's `follow-ups` box with its prompt bar empty, as the box's
    /// tip row says ("enter send now · ↑ select/edit · esc cancel"): "send now", "interrupt and
    /// send" or "steer". Nil when the box shows no such row: no box, or text in the bar (the row
    /// says "↑ to edit" then).
    nonisolated static func cursorFollowUpsEnterAction(onScreen screen: String) -> String? {
        let lines = DeckTranscriptFallback.stripANSI(screen)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .suffix(45)
        var inBox = false
        var action: String?
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("┌"), trimmed.lowercased().contains("follow-ups") {
                inBox = true
                action = nil
                continue
            }
            guard inBox else { continue }
            if trimmed.hasPrefix("└") {
                inBox = false
                continue
            }
            guard let tip = trimmed.range(of: "enter "), let end = trimmed.range(of: " · ↑ select/edit"),
                  tip.upperBound <= end.lowerBound else { continue }
            action = String(trimmed[tip.upperBound..<end.lowerBound])
        }
        return action
    }

    private func sendFirstFollowUpNow(turnID: String, threadKey key: String, agent: String) async {
        let tooLate = Self.sendNowTooLateMessage(agent: agent)
        let queuedTurns = (activeTranscript?.turns ?? []).filter { $0.id.hasPrefix(DeckPendingPrompt.terminalQueuedIDPrefix) }
        guard let index = queuedTurns.firstIndex(where: { $0.id == turnID }) else {
            showToast(tooLate)
            return
        }
        guard index == 0 else {
            showToast("\(agent) 只能立即发送排在最前的一条")
            return
        }
        guard let (target, port) = terminalInputTarget(), target == key else {
            showToast("读不到 \(agent) 的终端，无法立即发送")
            return
        }
        terminalInputPause = DeckTerminalInputPause(threadKey: key, until: Date().addingTimeInterval(Self.sendNowWait + 4))
        defer { if terminalInputPause?.threadKey == key { terminalInputPause = nil } }

        guard let screen = await port.readScreen(),
              let shown = DeckLocalTrackAReader.cursorQueuedMessages(onScreen: screen), let first = shown.first else {
            showToast(tooLate)
            return
        }
        // The box offers Enter only while the bar is empty: text there would go instead.
        guard Self.cursorFollowUpsEnterAction(onScreen: screen) != nil else {
            showToast("\(agent) 的输入框里有未发送的内容，Enter 会发出它，所以没有立即发送；请先在终端里清空")
            return
        }
        guard Self.sameQueuedText(first, queuedTurns[0].text) else {
            showToast("\(agent) 队列最前的消息已经变了，没有立即发送")
            return
        }
        do {
            try await port.pressKey("enter")
        } catch {
            showToast("没能操作 \(agent) 的终端，无法立即发送")
            return
        }
        let deadline = Date().addingTimeInterval(Self.sendNowWait)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: Self.promptEditPollNanoseconds)
            guard let after = await port.readScreen() else { continue }
            let now = DeckLocalTrackAReader.cursorQueuedMessages(onScreen: after) ?? []
            if now.count < shown.count || now.first != first {
                showToast("已立即发送")
                return
            }
        }
        showToast("\(agent) 没有立即发送，消息还在它的队列里")
    }

    /// The first follow-up Cursor's box shows against the bubble's text, which may spell out a
    /// paste the box shows as a token, or be cut where the box is not.
    nonisolated static func sameQueuedText(_ shown: String, _ bubble: String) -> Bool {
        let a = DeckTerminalInputBox.normalized(shown)
        let b = DeckTerminalInputBox.normalized(bubble)
        if a == b { return true }
        if a.contains("[Pasted text") { return true }
        let prefix = String(a.prefix(24))
        return !prefix.isEmpty && b.hasPrefix(prefix)
    }
}
