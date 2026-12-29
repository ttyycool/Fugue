import Foundation

/// A side question's card the user took away: not shown again for the same exchange.
struct DeckDismissedSideQuestion: Equatable {
    var question: String
    /// What the log held then: nil when the question had no answer yet.
    var logged: DeckSideChat?
    /// The server's id of it, when the server told of it.
    var serverID: String?
    var at = Date()
}

/// Claude Code's side questions (`/btw`), asked from Deck's composer or in the terminal, shown in
/// a card of their own beside the composer, apart from the conversation they do not belong to.
/// The terminal's server tells of them, as of the other agents' (`DeckStore+ServerSideQuestions`);
/// only where it is older than `side_chats.v1` are they read here: the answer from the session's log
/// (`noteLoggedSideChat`), of an older Claude Code from the panel in its terminal
/// (`DeckClaudeSidePanel`) while the tab is selected.
extension DeckStore {
    /// Side questions kept per composer; older ones go.
    static let keptSideQuestions = 3
    /// Rows the panel is scrolled down by, at most, to read an answer longer than it.
    static let sideQuestionScrollLimit = 60

    /// The latest side question of the selected tab, shown above the composer.
    public var activeSideQuestion: DeckSideQuestion? {
        guard let key = activeThreadKey else { return nil }
        return sideQuestionsByThread[key]?.last
    }

    /// `/btw <question>` was typed into the tab of `threadKey`.
    func noteSideQuestion(_ question: String, threadKey: String, readable: Bool) {
        var list = sideQuestionsByThread[threadKey] ?? []
        var item = DeckSideQuestion(question: question, state: readable ? .asking : .terminalOnly)
        if activeThreadKey == threadKey { item.loggedBefore = activeTranscript?.side_chat }
        list.append(item)
        dismissedSideQuestions[threadKey] = nil
        if list.count > Self.keptSideQuestions { list.removeFirst(list.count - Self.keptSideQuestions) }
        sideQuestionsByThread[threadKey] = list
        scrollToBottomTrigger &+= 1
    }

    /// A /btw panel open in the terminal for a question Deck did not send (typed in the Terminal
    /// app, or on another client): the card shows it, and the panel is read from then on as for
    /// one sent from the composer. A question already in the list (its panel opened again)
    /// is followed again instead of added twice.
    func adoptTerminalSideQuestion(threadKey: String, port: DeckTerminalInputPort) async {
        if let pane = await port.readSideChat() {
            adoptSideChat(pane, threadKey: threadKey)
            return
        }
        guard let panel = await port.readSidePanel(), let shown = panel.selectedQuestion,
              !shown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if sideQuestionsByThread[threadKey]?.contains(where: { DeckSideQuestion.sameQuestion($0.question, shownAs: shown) }) != true {
            noteSideQuestion(shown, threadKey: threadKey, readable: true)
        }
        applySidePanel(panel, threadKey: threadKey, reopening: true)
        await readSideQuestionPanel(threadKey: threadKey, port: port)
    }

    /// A question asked in the terminal's side chat, still being answered: the card waits for its
    /// answer. One answered already shows from the log, also when the conversation went on since.
    private func adoptSideChat(_ pane: DeckClaudeSideChatPane, threadKey: String) {
        guard let shown = pane.question else { return }
        if let logged = activeTranscript?.side_chat, !pane.answering {
            if DeckSideQuestion.sameQuestion(logged.question, shownAs: shown) { showLoggedSideChat(logged, threadKey: threadKey) }
            return
        }
        guard pane.answering, sideQuestionsByThread[threadKey]?.last.map({ DeckSideQuestion.sameQuestion($0.question, shownAs: shown) && $0.state == .asking }) != true else { return }
        if let gone = dismissedSideQuestions[threadKey], gone.logged == nil, DeckSideQuestion.sameQuestion(gone.question, shownAs: shown) { return }
        noteSideQuestion(shown, threadKey: threadKey, readable: true)
        applySideChat(pane, threadKey: threadKey)
    }

    /// The conversation as just read: the answer of a side question in its card, and a card for
    /// one asked in the terminal, unless the user has written in the conversation since.
    func noteLoggedSideChat(_ transcript: DeckStructuredTranscript, threadKey: String) {
        guard let logged = transcript.side_chat, !logged.answer.isEmpty, serverSideQuestionTarget()?.route.chats != true else { return }
        if var list = sideQuestionsByThread[threadKey] {
            for index in list.indices.reversed() {
                var item = list[index]
                guard item.take(logged) else { continue }
                if item != list[index] {
                    list[index] = item
                    sideQuestionsByThread[threadKey] = list
                }
                return
            }
            // A newer question is being answered.
            if list.last?.state == .asking { return }
        }
        if !logged.followed { showLoggedSideChat(logged, threadKey: threadKey) }
    }

    private func showLoggedSideChat(_ logged: DeckSideChat, threadKey: String) {
        if let gone = dismissedSideQuestions[threadKey],
           gone.logged.map({ logged.isSameExchange(as: $0) }) ?? DeckSideQuestion.sameQuestion(gone.question, shownAs: logged.question) { return }
        var item = DeckSideQuestion(question: logged.question)
        guard item.take(logged) else { return }
        var list = sideQuestionsByThread[threadKey] ?? []
        if let last = list.last, last.inSideChat, last.answer == item.answer, last.question == item.question { return }
        list.append(item)
        sideQuestionsByThread[threadKey] = Array(list.suffix(Self.keptSideQuestions))
    }

    private func applySideChat(_ pane: DeckClaudeSideChatPane?, threadKey: String) {
        guard var list = sideQuestionsByThread[threadKey] else { return }
        let activity = threadActivityByKey[threadKey]
        let busy = activity == .working || activity == .waiting_for_user
        for index in list.indices where list[index].isFollowed { list[index].follow(pane, busy: busy) }
        if list != sideQuestionsByThread[threadKey] { sideQuestionsByThread[threadKey] = list }
    }

    /// Another question was asked in the terminal while the card's waits: the log has the answer of
    /// the latest one only, so the card goes on to that. Not from one just sent, which the pane may
    /// not show yet, nor to one asked before it.
    private func goOnToLaterQuestion(_ pane: DeckClaudeSideChatPane, threadKey: String) {
        guard let shown = pane.question, let list = sideQuestionsByThread[threadKey], let last = list.last,
              last.state == .asking, Date().timeIntervalSince(last.askedAt) > DeckSideQuestion.panelGrace,
              !list.contains(where: { DeckSideQuestion.sameQuestion($0.question, shownAs: shown) }) else { return }
        if !pane.answering, activeTranscript?.side_chat?.isSameExchange(as: last.loggedBefore) == true { return }
        adoptSideChat(pane, threadKey: threadKey)
    }

    func hasOpenSideQuestion(threadKey: String) -> Bool {
        sideQuestionsByThread[threadKey]?.contains { $0.isFollowed } ?? false
    }

    /// Reads Claude Code's panel into the side questions of `threadKey`. An answer longer than
    /// the panel is read by scrolling the panel down (its ↓ takes no other key).
    func readSideQuestionPanel(threadKey: String, port: DeckTerminalInputPort) async {
        let pane = await port.readSideChat()
        // Its pane was closed or hidden: the side chat answers all the same.
        if pane != nil || sideQuestionsByThread[threadKey]?.last?.inSideChat == true {
            applySideChat(pane, threadKey: threadKey)
            if let pane { goOnToLaterQuestion(pane, threadKey: threadKey) }
            return
        }
        var panel = await port.readSidePanel()
        applySidePanel(panel, threadKey: threadKey)
        var presses = 0
        while let shown = panel, !shown.answering, shown.hasMoreBelow, presses < Self.sideQuestionScrollLimit,
              let selected = shown.selectedQuestion,
              sideQuestionsByThread[threadKey]?.contains(where: { $0.panelOpen && DeckSideQuestion.sameQuestion($0.question, shownAs: selected) }) == true,
              // Not while Deck sends to the terminal: it closes the panel, and ↓ would go to the
              // input box (Claude Code's ↓ opens its background tasks there).
              !terminalInputPaused(threadKey: threadKey) {
            do { try await port.pressKey("down") } catch { return }
            presses += 1
            try? await Task.sleep(nanoseconds: 60_000_000)
            panel = await port.readSidePanel()
            applySidePanel(panel, threadKey: threadKey)
            // The panel did not move: nothing more to read this way.
            if panel?.answerRows == shown.answerRows { break }
        }
    }

    private func applySidePanel(_ panel: DeckClaudeSidePanel?, threadKey: String, closed: Bool = false, reopening: Bool = false) {
        guard var list = sideQuestionsByThread[threadKey] else { return }
        var changed = false
        // `reopening`: the panel was opened again in the terminal, so the question it shows is
        // followed again even after its card had seen the panel close.
        for index in list.indices where list[index].panelOpen || list[index].state == .asking
            || (reopening && panel?.selectedQuestion.map { DeckSideQuestion.sameQuestion(list[index].question, shownAs: $0) } == true) {
            guard list[index].state != .terminalOnly, !list[index].inSideChat else { continue }
            let before = list[index]
            // Another question's answer showing means this one's panel was closed meanwhile.
            if let panel, let shown = panel.selectedQuestion,
               !DeckSideQuestion.sameQuestion(list[index].question, shownAs: shown),
               list[(index + 1)...].contains(where: { DeckSideQuestion.sameQuestion($0.question, shownAs: shown) }) {
                list[index].update(from: nil, closed: true)
            } else {
                list[index].update(from: panel, closed: closed)
            }
            changed = changed || list[index] != before
        }
        if changed { sideQuestionsByThread[threadKey] = list }
    }

    /// Deck closed the panel (to send something else).
    func noteSidePanelClosed(threadKey: String) {
        applySidePanel(nil, threadKey: threadKey, closed: true)
    }

    /// Closes Claude Code's panel in the terminal, which holds its input box until then. Space,
    /// not Esc: should the panel be gone already, Esc would interrupt the agent's turn.
    func closeSideQuestionPanel(id: String) {
        guard let key = activeThreadKey, let item = sideQuestionsByThread[key]?.first(where: { $0.id == id && $0.panelOpen }) else { return }
        if item.fromServer {
            closeServerSideQuestionPanel(threadKey: key)
            return
        }
        guard let (targetKey, port) = terminalInputTarget(), targetKey == key else {
            noteSidePanelClosed(threadKey: key)
            return
        }
        Task { [weak self] in
            if await port.readSidePanel() != nil {
                try? await port.write(" ")
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
            let panel = await port.readSidePanel()
            self?.applySidePanel(panel, threadKey: key, closed: panel == nil)
        }
    }

    /// Takes the card away, closing the terminal's panel first when it still shows.
    public func dismissSideQuestion(id: String) {
        guard let key = activeThreadKey else { return }
        if let target = serverSideQuestionTarget(), target.route.chats, let item = sideQuestionsByThread[key]?.first(where: { $0.id == id }) {
            dismissServerSideQuestion(item, target: target)
            return
        }
        if sideQuestionsByThread[key]?.contains(where: { $0.id == id && $0.panelOpen }) == true {
            closeSideQuestionPanel(id: id)
        }
        if let gone = sideQuestionsByThread[key]?.first(where: { $0.id == id }), gone.fromServer {
            dismissedSideQuestions[key] = DeckDismissedSideQuestion(question: gone.question, serverID: gone.serverID)
        } else if let gone = sideQuestionsByThread[key]?.first(where: { $0.id == id }), gone.inSideChat {
            dismissedSideQuestions[key] = DeckDismissedSideQuestion(
                question: gone.question, logged: gone.state == .answered ? activeTranscript?.side_chat : nil)
        }
        sideQuestionsByThread[key]?.removeAll { $0.id == id }
        if sideQuestionsByThread[key]?.isEmpty == true { sideQuestionsByThread[key] = nil }
    }
}
