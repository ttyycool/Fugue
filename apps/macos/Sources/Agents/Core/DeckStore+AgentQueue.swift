import Foundation

/// What a terminal's fugue-server says it did with the queue of the terminal's agent.
struct DeckAgentQueueAnswer: Decodable, Equatable, Sendable {
    /// `add`: the agent's own queue has the prompt; else it is to be typed.
    var queued: Bool?
    /// `sendNow`: the agent took what waited.
    var sent: Bool?
    /// `edit`: the queue's text, taken back.
    var text: String?
    /// Why nothing was done: `queue`, `input`, `unsent`, `unread`, `busy`, `first`, `unsupported`,
    /// `gone`, `request`.
    var refused: String?
}

/// `op` (`add`, `sendNow`, `edit`, `clear`) with a prompt's text.
typealias DeckAgentQueueCall = @Sendable (_ op: String, _ text: String) async throws -> DeckAgentQueueAnswer

extension DeckServerFeatureName {
    /// `block.agent_queue {block_id, op, text}`.
    public static let agentQueue = "block.agent_queue"
}

extension DeckServerClient {
    func agentQueue(blockID: String, op: String, text: String) async throws -> DeckAgentQueueAnswer {
        let data = try await rpcRaw(method: "block.agent_queue", params: ["block_id": blockID, "op": op, "text": text], timeout: 30)
        return try JSONDecoder().decode(DeckAgentQueueAnswer.self, from: data)
    }
}

/// The prompts that wait in the selected tab's agent, worked by the tab's server
/// (`fugue_conversations::agent_queue`), as the web page has them: 立即发送, 编辑, and emptying the input
/// box before a prompt, on this Mac and on other hosts. The server also sends what an interrupt
/// left waiting there. Deck works the terminal itself where the server is older
/// (`DeckStore+QueuedSendNow`, `DeckStore+PromptEdit`, `DeckStore+QueueAfterInterrupt`).
extension DeckStore {
    /// Asks the selected tab's server; nil when that is older.
    func agentQueueCall(threadKey: String) -> DeckAgentQueueCall? {
        guard !isDemoShowcase, threadKey == activeThreadKey, selectedAppServerThread == nil, let block = selectedBlock else { return nil }
        if let override = agentQueueOverride { return override(threadKey) }
        let blockID = block.block_id
        let features = (serverFeaturesByBlockID[blockID] ?? nil) ?? directServerFeatures[selectedHostID]
        guard features?.contains(DeckServerFeatureName.agentQueue) == true,
              let server = terminalRoute(block: blockID) ?? connectedClient(hostID: selectedHostID) else { return nil }
        return { op, text in try await server.agentQueue(blockID: blockID, op: op, text: text) }
    }

    /// Runs `op` for the prompt `promptID` while nothing else of Deck's works the tab's terminal.
    /// Nil when the server did not answer.
    private func askAgentQueue(_ call: DeckAgentQueueCall, op: String, text: String, promptID: String?, threadKey key: String) async -> DeckAgentQueueAnswer? {
        await letPromptReachQueue(promptID, threadKey: key)
        terminalInputPause = DeckTerminalInputPause(threadKey: key, until: Date().addingTimeInterval(30))
        defer { if terminalInputPause?.threadKey == key { terminalInputPause = nil } }
        return try? await call(op, text)
    }

    /// A prompt typed a moment ago may not have reached the agent's queue yet.
    func letPromptReachQueue(_ promptID: String?, threadKey key: String) async {
        guard let promptID, let sent = pendingPromptsByThread[key]?.first(where: { $0.id == promptID })?.sentAt else { return }
        let wait = Self.promptEditTypedSettle - Date().timeIntervalSince(sent)
        if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
    }

    /// 立即发送: true once the agent took it; says why not otherwise.
    func sendQueueNow(_ call: DeckAgentQueueCall, text: String, promptID: String?, threadKey key: String, agent: String) async -> Bool {
        let answer = await askAgentQueue(call, op: "sendNow", text: text, promptID: promptID, threadKey: key)
        if answer?.sent == true { return true }
        switch answer?.refused {
        case "queue": showToast(Self.sendNowTooLateMessage(agent: agent))
        case "input": showToast("\(agent) 的输入框里有未发送的内容，Enter 会把它一起发出，所以没有立即发送；请先在终端里清空")
        case "first": showToast("\(agent) 只能立即发送排在最前的一条")
        case "busy": showToast("\(agent) 又开始工作了，会在这一轮结束后处理这条消息")
        case "unsent": showToast("\(agent) 没有立即发送，消息还在它的队列里")
        default: showToast("没能操作 \(agent) 的终端，无法立即发送")
        }
        return false
    }

    /// 编辑: the agent's whole queue back in the composer.
    func pullBackQueue(_ call: DeckAgentQueueCall, promptID: String, threadKey key: String, agent: String) async {
        let queued = agentQueuedPrompts(undeliveredPrompts(for: key, in: activeTranscript))
        let answer = await askAgentQueue(call, op: "edit", text: "", promptID: promptID, threadKey: key)
        guard let text = answer?.text else {
            switch answer?.refused {
            case "queue": showToast(Self.promptEditTooLateMessage(agent: agent))
            case "input": showToast("\(agent) 的输入框里有未发送的内容，为免弄丢它，没有编辑；请先在终端里清空")
            case "unread": showToast("\(agent) 排队的消息太长，没能从终端里完整读出来，没有编辑；它还在队列里")
            default: showToast("没能操作 \(agent) 的终端，无法编辑")
            }
            return
        }
        let back = Self.takenBack(text, of: queued)
        removePendingPrompts(back.prompts.map(\.id), threadKey: key)
        // A message queued in the terminal came along: the text as the terminal had it.
        restoreDrafts(back.prompts, threadKey: key, text: back.only ? nil : text)
        if back.prompts.count > 1 || !back.only { showToast("已把排队中的消息一起取回输入框") }
    }

    /// The prompts of `queued` in `text`, in order, and whether it holds nothing else.
    nonisolated static func takenBack(_ text: String, of queued: [DeckPendingPrompt]) -> (prompts: [DeckPendingPrompt], only: Bool) {
        var rest = Substring(DeckPendingPromptMatch.normalize(text))
        var prompts: [DeckPendingPrompt] = []
        var only = true
        for prompt in queued {
            let own = DeckPendingPromptMatch.normalize(prompt.text)
            guard !own.isEmpty else {
                // Only images, which the text names and `normalize` leaves out.
                if !prompt.images.isEmpty { prompts.append(prompt) }
                continue
            }
            guard let found = rest.range(of: own) else { continue }
            if found.lowerBound != rest.startIndex { only = false }
            prompts.append(prompt)
            rest = rest[found.upperBound...]
        }
        return (prompts, only && rest.isEmpty)
    }

    /// Before a prompt goes to a terminal whose input box Deck does not read itself (Antigravity's,
    /// one on another host): its server empties the box. False when text stays there.
    func clearInputByServer() async -> Bool {
        guard let key = activeThreadKey, let call = agentQueueCall(threadKey: key) else { return true }
        let answer = await askAgentQueue(call, op: "clear", text: "", promptID: nil, threadKey: key)
        guard answer?.refused == "input" else { return true }
        terminalInputFailure = "终端输入框里有未发送的内容，Fugue Agents 没能清空它；为免两段拼在一起"
        return false
    }
}
