import Foundation

/// A prompt Deck handed to Codex's or TRAE's own queue (`DeckPromptDelivery.runQueue`) that still
/// waits there when the user interrupts the agent's turn (Esc in its terminal).
///
/// Codex starts its queue by itself when a turn ends normally. After an interrupted turn (the
/// rollout's `turn_aborted`, reason `interrupted`, read as the "已中断" notice) it left a queued
/// prompt alone: user report 2026-12-20, codex-cli 0.179, the prompt waited until it was sent by
/// hand. The user chose that Fugue then sends it, as 立即发送 does: one Enter on the agent's empty
/// input box, once the agent rests. TRAE (0.223) is Codex's fork with the same queue.
///
/// Who acts: whoever handed the prompt to the queue. The tab's server for the ones it queued
/// (`fugue_conversations::queue_after_interrupt`; Deck's too since it has `block.agent_queue`), Deck for
/// the prompts it queued itself on an older server (here). Neither acts for the other's, so no prompt has two owners. Enter sends
/// what the agent holds, so one press can take another owner's prompt along: each reads the
/// agent's state and screen again right before the key, and the second finds the agent at work or
/// its prompt no longer queued, and presses nothing.
///
/// The conditions, read right before the key: the conversation's last turn is the interrupt
/// notice; the agent is not working and asks nothing (no question, no dialog: its input box
/// shows); the input box is empty (Enter would submit text typed there: then nothing is pressed,
/// and the bubble says "已中断，这条消息还没发出" with 立即发送); for the automatic send, the screen
/// shows the prompt waiting above the input box (立即发送, clicked, does not need that). Or Codex
/// put the queued prompt back into its input box on the interrupt (it may do that instead of
/// keeping it queued): the box holds the prompt's text and nothing else (whitespace and the rows a
/// long prompt wraps over aside) and the queue no longer shows it; Enter then submits exactly the
/// prompt. The prompt with the user's own words, or anything else, is never sent.
///
/// Once per interrupt: Deck acts at most once per prompt and turn of the tab's activity (the
/// server's `turn`, +1 on each new turn). A press that started the prompt starts a turn, and the
/// prompt is in the log by a second interrupt; a press that did nothing is not repeated.
extension DeckStore {
    /// How long the agent rests after the interrupt before Deck presses: its screen and log settle.
    nonisolated(unsafe) static var interruptSendSettle: TimeInterval = 1.0

    /// The conversation's notice for an interrupted turn (`turn_aborted`, Claude Code's interrupt).
    nonisolated static let interruptedNotice = "已中断"

    /// The turn ended by an interrupt: the conversation's last turn is its notice.
    nonisolated static func turnEndedByInterrupt(_ transcript: DeckStructuredTranscript?) -> Bool {
        guard let last = transcript?.turns.last else { return false }
        // Older block.transcript snapshots flatten a notice to a system row.
        return (last.kind == .notice || last.kind == .system) && last.text == interruptedNotice
    }

    /// Deck handed `text` to the agent's own queue in tab `threadKey`.
    func noteAgentQueueDelivery(_ text: String, threadKey: String?) {
        guard let threadKey else { return }
        agentQueueDeliveries[threadKey, default: []].insert(Self.queueKey(text))
    }

    nonisolated static func queueKey(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The prompts of `waiting` (the selected tab's undelivered ones) that Deck handed to Codex's or
    /// TRAE's queue and an interrupted turn left there, the agent resting now.
    func promptsLeftByInterrupt(threadKey key: String, waiting: [DeckPendingPrompt]) -> [DeckPendingPrompt] {
        guard key == activeThreadKey, selectedAppServerThread == nil,
              let delivered = agentQueueDeliveries[key], !delivered.isEmpty else { return [] }
        let preset = DeckAgentPreset.infer(fromAgentName: activeThreadAgentName)
        guard preset == .codex || preset == .trae, Self.turnEndedByInterrupt(activeTranscript),
              !agentIsBusy(threadKey: key, transcript: activeTranscript) else { return [] }
        // A prompt can reach the queue before the first busy reading. Its
        // delivery receipt, not the optimistic bubble's ID, proves ownership.
        return waiting.filter { !heldPromptIDs.contains($0.id) && delivered.contains(Self.queueKey($0.text)) }
    }

    /// What is right before the key, read off the agent's terminal.
    enum InterruptedQueuePress: Equatable {
        case enter
        /// Not pressed: no input box (a dialog, a menu) or text in it.
        case leaveInput
        /// Not pressed by the automatic send: the screen does not show the prompt queued.
        case leaveQueue
    }

    /// `box`: the agent's input box (nil: none shows); `shown`: the screen shows the prompt
    /// queued; `auto`: Deck sending on its own, which needs `shown`; `prompt`: the prompt Deck
    /// queued. Never Enter with other text in the box: it would go instead, or with the queue. The
    /// box holding the prompt alone, no longer queued, is the prompt put back by the interrupt.
    nonisolated static func interruptedQueuePress(box: DeckTerminalInputBox?, shown: Bool, auto: Bool, prompt: String) -> InterruptedQueuePress {
        guard let box, !box.hasTokens else { return .leaveInput }
        if !box.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return restoredToBox(box.text, prompt: prompt) && !shown ? .enter : .leaveInput
        }
        if auto && !shown { return .leaveQueue }
        return .enter
    }

    /// Whether the input box holds `prompt` and nothing else, as the box draws it: spaces, line
    /// breaks and the rows a long prompt wraps over left out
    /// (`fugue_conversations::queue_after_interrupt::restored`).
    nonisolated static func restoredToBox(_ typed: String, prompt: String) -> Bool {
        let want = prompt.filter { !$0.isWhitespace }
        return !want.isEmpty && typed.filter { !$0.isWhitespace } == want
    }

    /// Whether the screen shows `prompt` waiting: in the rows above the agent's input box (its last
    /// `›` row), below the line that says the turn was interrupted when one shows there. Codex draws
    /// its queue there ("Queued follow-up inputs", "Messages to be submitted at end of turn",
    /// TRAE's "Queued for next turn"), an entry per row after `↳`, cut at the screen's edge.
    /// Matched on the prompt's first 24 characters with spaces left out, so a wrapped or cut
    /// preview still matches (`fugue_conversations::queue_after_interrupt::queue_shows`).
    nonisolated static func agentQueueShows(_ prompt: String, onScreen screen: String) -> Bool {
        let squash = { (s: Substring) in String(s.filter { !$0.isWhitespace }) }
        let needle = String(squash(Substring(prompt)).prefix(24))
        guard !needle.isEmpty else { return false }
        let rows = DeckTranscriptFallback.stripANSI(screen).replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
        let opensBox = { (row: Substring) -> Bool in
            let t = row.drop { $0 == " " || $0 == "│" }
            return t.hasPrefix(">") || t.hasPrefix("❯") || t.hasPrefix("›")
        }
        guard let end = rows.lastIndex(where: opensBox) else { return false }
        var region = Array(rows[max(0, end - 24)..<end])
        if let line = region.lastIndex(where: { $0.lowercased().contains("interrupted") }) {
            region = Array(region[(line + 1)...])
        }
        let marks: Set<Character> = ["│", "↳", "•", "└", "├"]
        let shown = region.map { row in
            squash(row.trimmingCharacters(in: .whitespaces).drop { marks.contains($0) || $0 == " " }[...])
        }.joined()
        return shown.contains(needle)
    }

    /// Looked at with the tab's terminal (`terminalInputTick`): sends a prompt an interrupt left in
    /// the agent's queue once the agent has rested a moment. True when it drove the terminal.
    func sendPromptsLeftByInterruptIfDue(threadKey key: String) async -> Bool {
        guard agentQueueCall(threadKey: key) == nil else { return false }
        let left = promptsLeftByInterrupt(threadKey: key, waiting: undeliveredPrompts(for: key, in: activeTranscript))
        let turn = serverActivityByKey[key]?.turn ?? 0
        let due = left.filter { !interruptSendTried.contains("\($0.id)|\(turn)") }
        guard let first = due.first, !promptEditsInFlight.contains(key) else {
            if left.isEmpty { interruptRestingSince.removeValue(forKey: key) }
            return false
        }
        // The rest has to settle first: the screen and the log catch up with the interrupt.
        guard let since = interruptRestingSince[key], since.turn == turn else {
            interruptRestingSince[key] = (turn, Date())
            return false
        }
        guard Date().timeIntervalSince(since.at) >= Self.interruptSendSettle else { return false }
        // A redraw can hide the input box or queue for a few ticks. Give
        // it a bounded window to appear, without retrying a key already sent.
        guard Date().timeIntervalSince(since.at) < Self.interruptSendSettle + 8 else { return false }
        promptEditsInFlight.insert(key)
        defer { promptEditsInFlight.remove(key) }
        return await sendAgentQueueNow(promptID: first.id, threadKey: key, agent: activeThreadAgentName, auto: true)
    }

    /// 立即发送 for a prompt an interrupt left in Codex's or TRAE's queue, and Deck's own send
    /// (`auto`). True once the agent took the queue.
    @discardableResult
    func sendAgentQueueNow(promptID: String, threadKey key: String, agent: String, auto: Bool) async -> Bool {
        let say = { (message: String) in if !auto { self.showToast(message) } }
        guard let (target, port) = terminalInputTarget(), target == key else {
            say("读不到 \(agent) 的输入框，无法立即发送")
            return false
        }
        terminalInputPause = DeckTerminalInputPause(threadKey: key, until: Date().addingTimeInterval(Self.sendNowWait + 4))
        defer { if terminalInputPause?.threadKey == key { terminalInputPause = nil } }

        // Right before the key: still left by the interrupt, the agent resting and asking nothing.
        let waiting = undeliveredPrompts(for: key, in: activeTranscript)
        guard let prompt = promptsLeftByInterrupt(threadKey: key, waiting: waiting).first(where: { $0.id == promptID }),
              activeTranscript?.pending_question == nil else {
            say(Self.sendNowTooLateMessage(agent: agent))
            return false
        }
        let turn = serverActivityByKey[key]?.turn ?? 0
        guard let screen = await port.readScreen() else {
            say("读不到 \(agent) 的终端，无法立即发送")
            return false
        }
        let shown = Self.agentQueueShows(prompt.text, onScreen: screen)
        let box = await port.readBox()
        guard key == activeThreadKey, (serverActivityByKey[key]?.turn ?? 0) == turn,
              activeTranscript?.interstitial == nil, activeTranscript?.pending_question == nil,
              activeTranscript?.approval == nil else { return false }
        let live = promptsLeftByInterrupt(threadKey: key, waiting: undeliveredPrompts(for: key, in: activeTranscript))
        guard live.contains(where: { $0.id == promptID }) else { return false }
        switch Self.interruptedQueuePress(box: box, shown: shown, auto: auto, prompt: prompt.text) {
        case .leaveInput:
            say(box == nil ? "读不到 \(agent) 的输入框，无法立即发送"
                : "\(agent) 的输入框里有未发送的内容，Enter 会把它一起发出，所以没有立即发送；请先在终端里清空")
            return false
        case .leaveQueue:
            return false
        case .enter:
            break
        }
        // One Enter takes the whole queue. A missing box, stale screen
        // or an open question did not consume that attempt.
        for pending in live { interruptSendTried.insert("\(pending.id)|\(turn)") }
        do {
            try await port.pressKey("enter")
        } catch {
            say("没能操作 \(agent) 的终端，无法立即发送")
            return false
        }
        // The queue took it: the prompt gone from the screen's queue (or, where it never showed
        // there, the screen changed).
        let deadline = Date().addingTimeInterval(Self.sendNowWait)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: Self.promptEditPollNanoseconds)
            guard let after = await port.readScreen() else { continue }
            if !Self.agentQueueShows(prompt.text, onScreen: after) && (shown || after != screen) {
                agentQueueDeliveries[key]?.remove(Self.queueKey(prompt.text))
                markSentNow([prompt.id], threadKey: key)
                say("已立即发送")
                return true
            }
        }
        say("\(agent) 没有接收这条消息，它还在等待")
        return false
    }
}
