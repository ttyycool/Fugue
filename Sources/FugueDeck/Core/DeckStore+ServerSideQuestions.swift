import Foundation

/// A terminal's latest side question as its fugue-server tells it (`block.side_question`): the
/// `/btw` answers of the agents stand in a side chat's log or a panel of the terminal, which the
/// server reads (and scrolls, for a long one).
struct DeckServerSideQuestion: Decodable, Equatable, Sendable {
    struct Exchange: Decodable, Equatable, Sendable {
        var question: String
        var state: String
        var answer: String
    }

    var id: String
    var question: String
    /// `asking`, `answered` or `unanswered`.
    var state: String
    var answer: String
    /// The answer is Markdown (from a log), not rows read off the screen.
    var markdown: Bool
    var partial: Bool
    var streaming: Bool
    var panel_open: Bool
    /// The conversation went on since.
    var followed: Bool
    // Of a server with `side_chats.v1`:
    /// A side chat, which the terminal shows; `question` and the rest are of its latest exchange.
    var chat: Bool?
    /// It can be asked on.
    var asks: Bool?
    /// Why an answer that the terminal shows is not here yet: `turn`, `first_message`.
    var waits: String?
    var exchanges: [Exchange]?
}

extension DeckServerFeatureName {
    /// `block.side_question {block_id, op}` (`read`, `close`, `leave`).
    public static let sideQuestion = "side_question.v1"
    /// Side chats in it, Claude Code's too: `ask {id, text}`, `dismiss {id}`, `refused` in the answer.
    public static let sideChats = "side_chats.v1"
}

struct DeckSideQuestionRequest: Equatable, Sendable {
    var op: String
    var id = ""
    var text = ""
}

struct DeckSideQuestionReply: Decodable, Equatable, Sendable {
    /// Nil: the terminal has none.
    var side_question: DeckServerSideQuestion?
    /// Why the terminal did not take what was asked for: `gone`, `blocked`, `input`, `unsent`.
    var refused: String?
}

extension DeckServerClient {
    /// `read` gives the terminal's latest side question; `close` closes the agent's panel first,
    /// `dismiss` a side chat too, or forgets the panel's answer; `ask` asks on in a side chat;
    /// `leave` gives the keys back to the conversation's input box, before anything is typed there
    /// (it throws when the agent does not give them back).
    func sideQuestion(blockID: String, request: DeckSideQuestionRequest) async throws -> DeckSideQuestionReply {
        var params = ["block_id": blockID, "op": request.op]
        if !request.id.isEmpty { params["id"] = request.id }
        if !request.text.isEmpty { params["text"] = request.text }
        // A long answer in a panel is read by scrolling it, for up to 5 s; a long question is typed.
        let data = try await rpcRaw(method: "block.side_question", params: params, timeout: request.op == "ask" ? 40 : 15)
        return try JSONDecoder().decode(DeckSideQuestionReply.self, from: data)
    }
}

/// Where Deck asks for a terminal's side question.
struct DeckSideQuestionRoute: Sendable {
    /// Nil when the terminal's server is older and has none.
    var call: (@Sendable (DeckSideQuestionRequest) async throws -> DeckSideQuestionReply)?
    /// The server has `side_chats.v1`: a card stands for what it tells, and goes with it.
    var chats = false
}

/// The side questions that the terminal's server tells of, on this Mac and on other hosts: of every
/// agent, but Claude Code's only where the server is new enough (`DeckStore+SideQuestions`).
extension DeckStore {
    /// How long the server may take to show a question just typed (Codex's side chat opens and
    /// gives the keys back first).
    static let serverSideQuestionGrace: TimeInterval = 15
    /// How often the server is asked while no answer is coming: for one asked in the terminal.
    static let idleSideQuestionInterval: TimeInterval = 3

    /// The selected tab, when its agent's side questions are told by its server; nil for Claude
    /// Code's under an older one.
    func serverSideQuestionTarget() -> (threadKey: String, agent: String, route: DeckSideQuestionRoute)? {
        guard !isDemoShowcase, let key = activeThreadKey, selectedAppServerThread == nil, activePendingTab == nil, hasActiveThread,
              let block = selectedBlock else { return nil }
        let cli = DeckComposerCLI(preset: currentThreadAgentPreset, agentName: activeThreadAgentName)
        // Not a tab whose agent gave way to another program (an older server does not say).
        guard block.agent.map({ ["claude", "codex", "traex", "cursor", "agy"].contains($0) }) ?? true else { return nil }
        let name = activeThreadAgentName
        if let override = sideQuestionRouteOverride {
            let route = override(key)
            return cli == .claude && !route.chats ? nil : (key, name, route)
        }
        let blockID = block.block_id
        let features = (serverFeaturesByBlockID[blockID] ?? nil) ?? directServerFeatures[selectedHostID]
        let chats = features?.contains(DeckServerFeatureName.sideChats) == true
        guard chats || cli != .claude else { return nil }
        guard features?.contains(DeckServerFeatureName.sideQuestion) == true,
              let server = terminalRoute(block: blockID) ?? connectedClient(hostID: selectedHostID) else {
            return (key, name, DeckSideQuestionRoute(call: nil))
        }
        return (key, name, DeckSideQuestionRoute(call: { try await server.sideQuestion(blockID: blockID, request: $0) }, chats: chats))
    }

    /// Asks the selected tab's server for its side question: often while one shows there, now and
    /// then for one asked in the terminal.
    func serverSideQuestionTick(now: Date = Date()) async {
        guard let target = serverSideQuestionTarget(), let call = target.route.call,
              !terminalInputPaused(threadKey: target.threadKey), !readingServerSideQuestion else { return }
        let followed = sideQuestionsByThread[target.threadKey]?.last.map { $0.fromServer && ($0.state == .asking || $0.streaming || $0.panelOpen || $0.isChat) } == true
        if !followed, let last = lastServerSideQuestionRead, last.threadKey == target.threadKey,
           now.timeIntervalSince(last.at) < Self.idleSideQuestionInterval { return }
        lastServerSideQuestionRead = (target.threadKey, now)
        readingServerSideQuestion = true
        defer { readingServerSideQuestion = false }
        // A read that failed says nothing: the next one does.
        do {
            let changes = sideQuestionChanges
            let reply = try await call(DeckSideQuestionRequest(op: "read"))
            // Asked on or closed from here meanwhile: that answer is the newer one.
            guard changes == sideQuestionChanges else { return }
            takeServerSideQuestion(reply.side_question, target: target)
        } catch {}
    }

    typealias SideQuestionTarget = (threadKey: String, agent: String, route: DeckSideQuestionRoute)

    private func takeServerSideQuestion(_ told: DeckServerSideQuestion?, target: SideQuestionTarget, now: Date = Date()) {
        guard target.route.chats else {
            takeServerSideQuestion(told, agent: target.agent, threadKey: target.threadKey, now: now)
            return
        }
        // Its card was taken away before the terminal had it: closed there as soon as it has.
        if let gone = dismissedSideQuestions[target.threadKey], gone.serverID == nil {
            if now.timeIntervalSince(gone.at) > Self.serverSideQuestionGrace {
                dismissedSideQuestions[target.threadKey] = nil
            } else if let told, DeckSideQuestion.sameQuestion(gone.question, shownAs: told.question) {
                dismissedSideQuestions[target.threadKey]?.serverID = told.id
                closeSideQuestionInTerminal(told.id, target: target)
            }
        }
        showWhatTheTerminalShows(told, agent: target.agent, threadKey: target.threadKey, now: now)
    }

    /// The one card there is: of what the server tells, or of a question just sent.
    private func showWhatTheTerminalShows(_ told: DeckServerSideQuestion?, agent: String, threadKey: String, now: Date) {
        let list = sideQuestionsByThread[threadKey] ?? []
        let told = told.flatMap { isDismissed($0, threadKey: threadKey) ? nil : $0 }
        let known = told.flatMap { told in list.first { $0.serverID == told.id } }
        var card: DeckSideQuestion?
        if var sent = list.last, sent.fromServer, sent.serverID == nil {
            if let told, known == nil, DeckSideQuestion.sameQuestion(sent.question, shownAs: told.question) {
                sent.take(told)
                card = sent
            } else if now.timeIntervalSince(sent.askedAt) < Self.serverSideQuestionGrace {
                // The terminal may show the one before until then.
                return
            } else if told == nil {
                if sent.state == .asking { sent.state = .unanswered }
                sent.streaming = false
                card = sent
            }
        }
        if card == nil, let told, known != nil || told.chat == true || !told.followed || told.panel_open {
            var item = known ?? DeckSideQuestion(question: told.question, askedAt: now, agent: agent)
            item.take(told)
            card = item
        }
        let next = card.map { [$0] }
        if next != sideQuestionsByThread[threadKey] { sideQuestionsByThread[threadKey] = next }
    }

    /// Takes a card away with what it stands for in the terminal; it comes back when that stays.
    func dismissServerSideQuestion(_ item: DeckSideQuestion, target: SideQuestionTarget) {
        dismissedSideQuestions[target.threadKey] = DeckDismissedSideQuestion(question: item.question, serverID: item.serverID)
        sideQuestionsByThread[target.threadKey] = nil
        if let id = item.serverID { closeSideQuestionInTerminal(id, target: target) }
    }

    private func closeSideQuestionInTerminal(_ id: String, target: SideQuestionTarget) {
        guard let call = target.route.call else { return }
        Task { [weak self] in
            let reply = try? await call(DeckSideQuestionRequest(op: "dismiss", id: id))
            guard let self else { return }
            self.sideQuestionChanges &+= 1
            if reply == nil || reply?.refused != nil {
                self.dismissedSideQuestions[target.threadKey] = nil
                self.showToast(reply?.refused == "blocked" ? "\(target.agent) 正在等你确认，处理完才能关闭终端里的这段顺便问" : "没能关闭终端里的这段顺便问，请到终端里关闭", warning: true)
            }
            if let reply { self.takeServerSideQuestion(reply.side_question, target: target) }
        }
    }

    /// What is typed under the selected tab's side chat, to ask on in it.
    public var sideQuestionDraft: String {
        get { activeThreadKey.flatMap { sideQuestionDrafts[$0] } ?? "" }
        set { if let key = activeThreadKey { sideQuestionDrafts[key] = newValue.isEmpty ? nil : newValue } }
    }

    /// Asks the draft in the side chat of the card `id`: the server types it into its input in the
    /// terminal. What did not go is back in the draft, with why.
    public func askOnInSideQuestion(id: String) {
        let text = sideQuestionDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let target = serverSideQuestionTarget(), let call = target.route.call,
              let index = sideQuestionsByThread[target.threadKey]?.firstIndex(where: { $0.id == id }),
              let item = sideQuestionsByThread[target.threadKey]?[index], item.asksOn, item.sending == nil, let chat = item.serverID else { return }
        let key = target.threadKey
        sideQuestionDrafts[key] = nil
        sideQuestionsByThread[key]?[index].sending = text
        askingOnInSideQuestion = Task { [weak self] in
            let reply = try? await call(DeckSideQuestionRequest(op: "ask", id: chat, text: text))
            guard let self else { return }
            self.sideQuestionChanges &+= 1
            if let at = self.sideQuestionsByThread[key]?.firstIndex(where: { $0.id == id }) { self.sideQuestionsByThread[key]?[at].sending = nil }
            if reply == nil || reply?.refused != nil {
                if self.sideQuestionDrafts[key] == nil { self.sideQuestionDrafts[key] = text }
                self.showToast(Self.whyNotAskedOn(reply?.refused, agent: target.agent), warning: true)
            }
            if let reply { self.takeServerSideQuestion(reply.side_question, target: target) }
        }
    }

    static func whyNotAskedOn(_ refused: String?, agent: String) -> String {
        switch refused {
        case "gone": return "终端里的这段顺便问已经关闭，没有发送"
        case "blocked": return "\(agent) 正在等你确认，处理完再继续问"
        case "input": return "没能把内容输入到终端的 /btw 输入框，没有发送"
        case "unsent": return "\(agent) 没有接收，内容还在终端的 /btw 输入框里，没有发出"
        default: return "没能确认是否发出，请先看一下终端再重发"
        }
    }

    /// What an older server told of the tab's latest side question, into its cards.
    func takeServerSideQuestion(_ told: DeckServerSideQuestion?, agent: String, threadKey: String, now: Date = Date()) {
        var list = sideQuestionsByThread[threadKey] ?? []
        let before = list
        defer { if list != before { sideQuestionsByThread[threadKey] = list.isEmpty ? nil : list } }
        let last = list.indices.last.flatMap { list[$0].fromServer ? $0 : nil }
        var index: Int?
        if let told {
            index = list.firstIndex { $0.serverID == told.id }
                ?? last.flatMap { list[$0].serverID == nil && DeckSideQuestion.sameQuestion(list[$0].question, shownAs: told.question) ? $0 : nil }
        }
        if index == nil {
            if let last, list[last].state == .asking {
                // One just sent, which the server may not have when it was asked.
                if list[last].serverID == nil, now.timeIntervalSince(list[last].askedAt) < Self.serverSideQuestionGrace { return }
                list[last].state = .unanswered
                list[last].streaming = false
            }
            guard let told, !told.followed || told.panel_open, !isDismissed(told, threadKey: threadKey) else { return }
            list.append(DeckSideQuestion(question: told.question, askedAt: now, agent: agent))
            list = Array(list.suffix(Self.keptSideQuestions))
            index = list.indices.last
        }
        guard let told, let index else { return }
        // What was asked before it is over, whatever the terminal still shows of it.
        for other in list.indices where other != index && list[other].fromServer {
            list[other].panelOpen = false
            list[other].streaming = false
        }
        list[index].take(told)
    }

    private func isDismissed(_ told: DeckServerSideQuestion, threadKey: String) -> Bool {
        guard let gone = dismissedSideQuestions[threadKey] else { return false }
        return gone.serverID.map { $0 == told.id } ?? DeckSideQuestion.sameQuestion(gone.question, shownAs: told.question)
    }

    /// `/btw <question>` was typed into the tab of `threadKey`, whose server tells its answer; an
    /// older one does not (`readable` false).
    func noteServerSideQuestion(_ question: String, agent: String, threadKey: String, readable: Bool) {
        var item = DeckSideQuestion(question: question, agent: agent)
        if !readable { item.state = .terminalOnly }
        var list = sideQuestionsByThread[threadKey] ?? []
        for other in list.indices where list[other].fromServer { list[other].panelOpen = false }
        list.append(item)
        dismissedSideQuestions[threadKey] = nil
        sideQuestionsByThread[threadKey] = Array(list.suffix(Self.keptSideQuestions))
        scrollToBottomTrigger &+= 1
    }

    /// Before anything is typed into the tab's input box: it gets the keys back from the agent's
    /// side chat or panel. False when they stay there.
    func leaveServerSideQuestion() async -> Bool {
        // One being typed there goes first.
        await askingOnInSideQuestion?.value
        guard let target = serverSideQuestionTarget(), let call = target.route.call else { return true }
        do {
            takeServerSideQuestion(try await call(DeckSideQuestionRequest(op: "leave")).side_question, target: target)
            return true
        } catch {
            terminalInputFailure = "终端的光标在 \(target.agent) 的 /btw 面板里，Fugue Agents 没能切回主对话；为免发进面板"
            return false
        }
    }

    func closeServerSideQuestionPanel(threadKey: String) {
        guard let target = serverSideQuestionTarget(), target.threadKey == threadKey, let call = target.route.call else { return }
        Task { [weak self] in
            do {
                let reply = try await call(DeckSideQuestionRequest(op: "close"))
                self?.takeServerSideQuestion(reply.side_question, target: target)
            } catch {
                self?.showToast("没能关闭终端里的回答面板，请到终端里关闭", warning: true)
            }
        }
    }
}
