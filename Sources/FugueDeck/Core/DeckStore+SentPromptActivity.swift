import Foundation

/// A prompt Deck typed into a terminal tab whose agent has not been seen working on it yet.
struct DeckSentPromptAwaitingStart: Equatable {
    /// The pending prompt's id (`DeckPendingPrompt.id`).
    var promptID: String
    var sentAt: Date
}

extension DeckStore {
    /// How long a sent prompt keeps its tab working while the agent says nothing newer. Claude
    /// Code and Codex report working within a fraction of a second of Enter (measured 2026-12-08:
    /// 15–140 ms); a prompt Codex takes through its app-server queue, about a second.
    static let sentPromptStartWait: TimeInterval = 10

    /// Deck shows a tab working as soon as it sends a prompt (`sendComposerMessage`). Until the
    /// agent takes it up, Fugue still has the record of the agent's last turn (done, idle, an
    /// error), and every reading taken in that time, a listing already on its way or the one an
    /// event brings 220 ms later, the conversation read on the next tick, said so: "思考中", the
    /// sidebar's dots and the header's state went, and came back once the agent reported
    /// working (user report 2026-12-08).
    ///
    /// So a reading that is not working does not end what the prompt started until the agent has
    /// been seen working on it, its log already has the answer (a turn over before any reading
    /// saw it), or `sentPromptStartWait` has passed (it never took the prompt). A question or a
    /// permission prompt the agent shows is said at once.
    func activityAfterSentPrompt(_ reported: DeckActivityState, threadKey: String,
                                 transcript: DeckStructuredTranscript?) -> DeckActivityState {
        guard let sent = sentPromptsAwaitingStart[threadKey] else { return reported }
        func release() -> DeckActivityState {
            sentPromptsAwaitingStart.removeValue(forKey: threadKey)
            return reported
        }
        if reported == .working || reported == .waiting_for_user { return release() }
        if Date().timeIntervalSince(sent.sentAt) > Self.sentPromptStartWait { return release() }
        if let transcript, Self.logAnswered(sent, threadKey: threadKey, transcript: transcript, pending: pendingPromptsByThread[threadKey]) {
            return release()
        }
        return .working
    }

    /// Whether the agent's log has the prompt and something after it from the agent.
    private static func logAnswered(_ sent: DeckSentPromptAwaitingStart, threadKey: String,
                                    transcript: DeckStructuredTranscript, pending: [DeckPendingPrompt]?) -> Bool {
        let stillWaiting = pending?.contains { $0.id == sent.promptID } ?? false
        guard !stillWaiting, let last = transcript.turns.last else { return false }
        return last.kind != .user
    }

    /// A prompt just typed into the tab of `threadKey` (`notePendingPrompt` noted it as `promptID`).
    func noteSentPromptAwaitingStart(promptID: String?, threadKey: String) {
        guard let promptID else { return }
        sentPromptsAwaitingStart[threadKey] = DeckSentPromptAwaitingStart(promptID: promptID, sentAt: Date())
    }
}
