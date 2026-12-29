import Foundation

/// What the composer held when a prompt was sent: its text, file chips, quotes and pasted
/// images. 编辑 on the prompt's bubble puts all of it back.
struct DeckPromptDraft: Equatable, Sendable {
    var text: String
    var chips: [DeckContextChip]
    var quotes: [DeckQuote]
    var images: [DeckPastedImage]
}

/// What 编辑 under a prompt that has not gone yet does.
public enum DeckPromptEditOffer: Hashable, Sendable {
    /// Deck still holds the prompt (a model or effort switch goes in first): it has not been
    /// typed, and is taken back whole.
    case withdraw
    /// Typed into Claude Code or Antigravity, which queued it behind its turn: pulled back with ↑,
    /// which takes every prompt queued there at once (`count` of them, this one included).
    case pullBack(count: Int)
}

/// How Claude Code's input box reads after ↑ was pressed to pull queued prompts back.
enum DeckQueuedPullBack: Equatable {
    /// An entry of its prompt history: its queue was empty, the prompts had gone to the agent.
    case history
    /// The queued prompts Deck sent, nothing else.
    case theseOnly
    /// Something else as well, or instead (a prompt typed in the terminal and queued there).
    case other
}

/// 编辑 on a prompt Deck shows as sent but the agent has not taken up yet.
///
/// A prompt Deck holds itself (`heldPromptIDs`: typed only once a model / effort switch is in)
/// is withdrawn: its send drops it, and the composer gets back what it held.
///
/// A prompt typed into Claude Code while it worked waits in Claude Code's queue ("Press up to
/// edit queued messages"). Deck does what the user would do in the terminal: with the input box
/// empty, ↑. Checked with Claude Code 2.1.346 (2026-12-13): ↑ moves every queued message into
/// the input box at once, joined by line breaks (its log: `queue-operation` `popAll`), the
/// cursor at the end; a pasted long prompt comes back as its "[Pasted text #1 +11 lines]" token;
/// with text already in the box, the queue goes in front of it. With the queue empty, ↑ recalls
/// the prompt history instead, the box's top rule titled "─── History 2/2 ───", and the entry
/// recalled is the prompt just delivered, word for word. That title, not the text, tells a
/// prompt pulled back from one that went to the agent at the very moment 编辑 was clicked.
///
/// Codex (0.177) and TRAE take a prompt typed while they work into the running turn at once
/// (Enter steers; Deck may also hand it to their app-server's queue), so there is nothing to
/// pull back there: they get 编辑 only while Deck holds the prompt.
extension DeckStore {
    /// How long after Deck typed a prompt it may not be in the agent's queue yet: the text, its
    /// Enter (`DeckPromptDelivery.typeAndSubmit`), the agent taking it.
    nonisolated(unsafe) static var promptEditTypedSettle: TimeInterval = 1.0
    /// How long Claude Code may take to show what ↑ brought into its input box.
    nonisolated(unsafe) static var promptEditPullWait: TimeInterval = 1.5
    static let promptEditPollNanoseconds: UInt64 = 80_000_000

    static func promptEditTooLateMessage(agent: String) -> String {
        "已发出，无法编辑：\(agent) 已经收到这条消息"
    }

    /// The prompts of `waiting` (a tab's undelivered prompts, in order) that Deck typed into
    /// the agent while it worked and the agent queued: those ↑ brings back.
    func agentQueuedPrompts(_ waiting: [DeckPendingPrompt]) -> [DeckPendingPrompt] {
        waiting.filter { $0.id.hasPrefix(DeckPendingPrompt.queuedIDPrefix) && !heldPromptIDs.contains($0.id) }
    }

    /// Whether the selected tab's agent lets its whole queue be pulled back or sent now: Claude
    /// Code in a terminal whose input box Deck reads and writes, or Claude Code and Antigravity
    /// through the tab's server.
    func canPullBackQueuedPrompts(threadKey: String) -> Bool {
        guard threadKey == activeThreadKey, selectedAppServerThread == nil, !isDemoShowcase else { return false }
        let preset = DeckAgentPreset.infer(fromAgentName: activeThreadAgentName)
        if preset == .claude || preset == .agy, agentQueueCall(threadKey: threadKey) != nil { return true }
        return preset == .claude && terminalInputTarget()?.threadKey == threadKey
    }

    /// 编辑 for each of `waiting` (the selected tab's undelivered prompts) that can be edited, by
    /// prompt id. None while an edit of the tab is under way.
    public func promptEditOffers(threadKey: String, waiting: [DeckPendingPrompt]) -> [String: DeckPromptEditOffer] {
        guard !waiting.isEmpty, !promptEditsInFlight.contains(threadKey) else { return [:] }
        var offers: [String: DeckPromptEditOffer] = [:]
        for prompt in waiting where heldPromptIDs.contains(prompt.id) && prompt.draft != nil {
            offers[prompt.id] = .withdraw
        }
        let queued = agentQueuedPrompts(waiting)
        if !queued.isEmpty, canPullBackQueuedPrompts(threadKey: threadKey) {
            for prompt in queued { offers[prompt.id] = .pullBack(count: queued.count) }
        }
        return offers
    }

    /// 编辑 under the prompt `id` of the selected tab.
    public func editPendingPrompt(id: String) {
        Task { await self.editPendingPromptNow(id: id) }
    }

    func editPendingPromptNow(id: String) async {
        guard let key = activeThreadKey, !promptEditsInFlight.contains(key) else { return }
        let agent = activeThreadAgentName
        let waiting = undeliveredPrompts(for: key, in: activeTranscript)
        guard let prompt = waiting.first(where: { $0.id == id }) else {
            showToast(Self.promptEditTooLateMessage(agent: agent))
            return
        }
        if heldPromptIDs.contains(id) {
            withdrawHeldPrompt(prompt, threadKey: key)
            return
        }
        guard agentQueuedPrompts(waiting).contains(where: { $0.id == id }), canPullBackQueuedPrompts(threadKey: key) else {
            showToast("\(agent) 不支持取回已发出的消息，无法编辑")
            return
        }
        promptEditsInFlight.insert(key)
        defer { promptEditsInFlight.remove(key) }
        if let call = agentQueueCall(threadKey: key) {
            await pullBackQueue(call, promptID: id, threadKey: key, agent: agent)
            return
        }
        await pullBackQueuedPrompts(promptID: id, threadKey: key, agent: agent)
    }

    /// The send of a held prompt drops it, and the composer gets back what it held.
    private func withdrawHeldPrompt(_ prompt: DeckPendingPrompt, threadKey key: String) {
        heldPromptIDs.remove(prompt.id)
        withdrawnPromptIDs.insert(prompt.id)
        removePendingPrompts([prompt.id], threadKey: key)
        restoreDrafts([prompt], threadKey: key)
    }

    /// Whether the send of held prompt `id` was withdrawn (编辑) and is to be dropped; forgets it.
    func takeWithdrawal(of id: String?) -> Bool {
        guard let id else { return false }
        return withdrawnPromptIDs.remove(id) != nil
    }

    private func pullBackQueuedPrompts(promptID: String, threadKey key: String, agent: String) async {
        let tooLate = Self.promptEditTooLateMessage(agent: agent)
        await letPromptReachQueue(promptID, threadKey: key)
        guard let (target, port) = terminalInputTarget(), target == key else {
            showToast("读不到 \(agent) 的输入框，无法编辑")
            return
        }
        // Nothing else of Deck's reads or types into the terminal meanwhile.
        terminalInputPause = DeckTerminalInputPause(threadKey: key, until: Date().addingTimeInterval(Self.promptEditPullWait + 4))
        defer { if terminalInputPause?.threadKey == key { terminalInputPause = nil } }

        guard let before = await port.readBoxShowingHistory() else {
            showToast("读不到 \(agent) 的输入框，无法编辑")
            return
        }
        // ↑ would put the queue in front of it, and emptying the box after would lose it.
        guard before.text.isEmpty, !before.recalledHistory else {
            showToast("\(agent) 的输入框里有未发送的内容，为免弄丢它，没有编辑；请先在终端里清空")
            return
        }
        // Right before ↑: still waiting in the agent's queue, the agent still in its turn.
        let queued = agentQueuedPrompts(undeliveredPrompts(for: key, in: activeTranscript))
        guard queued.contains(where: { $0.id == promptID }), agentIsBusy(threadKey: key, transcript: activeTranscript) else {
            showToast(tooLate)
            return
        }
        do {
            try await port.pressKey("up")
        } catch {
            showToast("没能操作 \(agent) 的终端，无法编辑")
            return
        }
        var pulled: DeckTerminalInputBox?
        let deadline = Date().addingTimeInterval(Self.promptEditPullWait)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: Self.promptEditPollNanoseconds)
            if let box = await port.readBoxShowingHistory(), !box.text.isEmpty || box.recalledHistory {
                pulled = box
                break
            }
        }
        guard let pulled else {
            // ↑ brought nothing: no queue, and no history to recall.
            showToast(tooLate)
            return
        }
        switch Self.pulledBack(pulled, queued: queued.map(\.text)) {
        case .history:
            // The queue had gone to the agent: ↑ recalled its history. Emptied again.
            if await emptyInputBox(pulled, port: port) {
                showToast(tooLate)
            } else {
                showToast(tooLate + "；↑ 调出的历史留在了它的输入框里，请在终端里清空")
            }
        case .other:
            // Not only Deck's prompts: back in the queue as they were, with Enter.
            try? await port.pressKey("enter")
            showToast("\(agent) 的队列里还有别的消息，Fugue Agents 没有取回，已原样放回队列")
        case .theseOnly:
            guard await emptyInputBox(pulled, port: port) else {
                try? await port.pressKey("enter")
                showToast("没能清空 \(agent) 的输入框，取回的消息已放回它的队列，没有编辑")
                return
            }
            removePendingPrompts(queued.map(\.id), threadKey: key)
            restoreDrafts(queued, threadKey: key)
            if queued.count > 1 { showToast("已把排队中的 \(queued.count) 条消息一起取回输入框") }
        }
    }

    /// What ↑ brought into Claude Code's input box, against the texts of the prompts Deck saw
    /// queued there, in order. The screen may wrap or join their lines differently; a token
    /// stands for what it does not spell out (a pasted long prompt, a pasted image).
    nonisolated static func pulledBack(_ box: DeckTerminalInputBox, queued texts: [String]) -> DeckQueuedPullBack {
        if box.recalledHistory { return .history }
        let expected = DeckTerminalInputBox.normalized(texts.joined(separator: "\n"))
        guard box.hasTokens else {
            return DeckTerminalInputBox.normalized(box.text) == expected ? .theseOnly : .other
        }
        let parts = DeckTerminalInputBox.spelledOutParts(box.text)
        var rest = Substring(expected)
        for part in parts {
            guard let found = rest.range(of: part) else { return .other }
            rest = rest[found.upperBound...]
        }
        return .theseOnly
    }

    /// Deletes what the input box shows from its end, as `clearTerminalInputBeforeSending` does,
    /// also a recalled history entry. False when the box did not empty.
    private func emptyInputBox(_ shown: DeckTerminalInputBox, port: DeckTerminalInputPort) async -> Bool {
        var box = shown
        for _ in 0..<3 {
            guard box.cursorAtEnd else { return false }
            try? await port.write(Self.backspaces(Self.clearingCount(box.text)))
            for _ in 0..<6 {
                try? await Task.sleep(nanoseconds: Self.promptEditPollNanoseconds)
                guard let after = await port.readBoxShowingHistory() else { continue }
                if after.text.isEmpty, !after.recalledHistory { return true }
                box = after
            }
        }
        return false
    }

    func removePendingPrompts(_ ids: [String], threadKey key: String) {
        let gone = Set(ids)
        guard var pending = pendingPromptsByThread[key] else { return }
        pending.removeAll { gone.contains($0.id) }
        pendingPromptsByThread[key] = pending.isEmpty ? nil : pending
        if let awaiting = sentPromptsAwaitingStart[key], gone.contains(awaiting.promptID) {
            sentPromptsAwaitingStart.removeValue(forKey: key)
        }
    }

    /// The composer of `key` gets back what `prompts` were sent from, oldest first, in front of
    /// anything typed there since: nothing in it is replaced. `text` stands for the prompts' own.
    func restoreDrafts(_ prompts: [DeckPendingPrompt], threadKey key: String, text own: String? = nil) {
        let drafts = prompts.map { $0.draft ?? DeckPromptDraft(text: $0.text, chips: [], quotes: [], images: []) }
        let restored = own ?? drafts.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n\n")
        let current = draftsByThread[key] ?? ""
        let text = [restored, current].filter { !$0.isEmpty }.joined(separator: "\n\n")
        setDraftText(text, for: key)
        var chips: [DeckContextChip] = []
        for draft in drafts {
            for image in draft.images { DeckPastedImages.shared.restore(image) }
            chips += draft.chips
        }
        for chip in contextChipsByThread[key] ?? [] { chips.append(chip) }
        var seen = Set<String>()
        contextChipsByThread[key] = chips.filter { seen.insert($0.id).inserted }
        let quotes = drafts.flatMap(\.quotes)
        if !quotes.isEmpty { quotesByThread[key] = quotes + (quotesByThread[key] ?? []) }
        composerFocusRequest &+= 1
    }
}
