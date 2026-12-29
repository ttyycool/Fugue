import Foundation

/// The conversations of this Mac's agent tabs, ready before they are opened.
///
/// A switch to a tab never visited showed nothing until the tab's conversation was read: a capture
/// of its terminal from this Mac's server, then up to 4 MB of the agent's log (tens to hundreds of
/// milliseconds, longer at launch while everything else starts). The covered conversation stayed
/// blank all that time, and with the reveal's fallback counted from the switch it was then shown
/// in the middle of its placement (user report on build 485: blank for seconds after a switch).
///
/// So the end of each agent tab's log (`DeckLocalTrackAReader.quickTailByteLimit`, its last few
/// turns) is read in the background after this Mac's tabs are listed, one tab after the other at
/// utility priority, and shown the moment the tab is opened. The usual read follows as before and
/// brings the earlier turns (above what is on screen) and the screen-derived state.
///
/// A tab opened before shows the conversation as it was left. When its agent has gone on since,
/// its log's end is read ahead as well and shown with it: not the old end first, then the new one.
extension DeckStore {
    /// At most this many tabs are read ahead per listing.
    static let readAheadLimit = 24
    /// A conversation read ahead longer ago than this is read again at the next listing.
    static let readAheadMaxAge: TimeInterval = 120

    /// What a tab shows the moment it is opened: the conversation as it was left or, when its
    /// agent has gone on since, what was read ahead with the turns shown before it; for a tab
    /// never opened, what was read ahead.
    func transcriptOnOpening(_ key: String) -> DeckStructuredTranscript? {
        let ahead = readAheadTranscripts[key]
        guard let left = leftTranscripts.last(where: { $0.key == key }) else { return ahead?.transcript }
        guard let ahead, ahead.at > left.at, !Self.endsAlike(ahead.transcript, left.transcript) else { return left.transcript }
        let now = Self.keepingEarlierTurns(withSentImages(ahead.transcript, threadKey: key), shown: left.transcript)
        // The log's end can be inside one long turn and hold none of the turns shown before. The
        // ones the reader asked for (加载更早的记录) stay: the usual read then adds what is new.
        let drops = left.transcript.earlier_loaded == true && now.earlier_loaded != true
            && now.source_path == left.transcript.source_path
        return drops ? left.transcript : now
    }

    /// Whether two reads of a log end with the same turn, however much of its beginning each has:
    /// the agent's terminal drew something, and its conversation is the same. What follows the
    /// log's turns (an error on the screen, prompts queued in the terminal) is the screen's: a
    /// read ahead has none of it.
    static func endsAlike(_ a: DeckStructuredTranscript, _ b: DeckStructuredTranscript) -> Bool {
        func last(_ turns: [DeckTranscriptTurn]) -> DeckTranscriptTurn? { turns.last { $0.logOffset != nil } ?? turns.last }
        guard a.source_path == b.source_path, let x = last(a.turns), let y = last(b.turns), x.kind == y.kind else { return false }
        if let step = x.steps.last { return step == y.steps.last }
        return y.steps.isEmpty && x.id == y.id && x.text == y.text
    }

    /// Reads the ends of the logs of this Mac's agent tabs not read yet (or read a while ago), off
    /// the main thread. Called after each listing of this Mac's tabs; one pass at a time.
    func readAheadSidebarConversations(now: Date = Date()) {
        guard !isDemoShowcase, readAheadTask == nil else { return }
        let localID = DeckHostConfig.localMac.id
        guard let host = hosts.first(where: { $0.id == localID }) else { return }
        let left = Dictionary(leftTranscripts.map { ($0.key, $0.outputSeq) }, uniquingKeysWith: { $1 })
        var work: [(key: String, block: DeckBlockSnapshot)] = []
        var listed: Set<String> = []
        listed.reserveCapacity(readAheadTranscripts.count + 64)
        let memo = rowMemo
        for session in host.sessions {
            for window in session.windows {
                let (tab, key) = memo.keyed(window, host: localID, sessionID: session.session_id)
                listed.insert(key)
                // A tab Deck just started an agent in reads the new conversation as it comes
                // (`freshConversationsByWindowID`), not what its log ends with now.
                guard key != activeThreadKey,
                      freshConversationsByWindowID[window.fugueWindowID] == nil,
                      launchedAgentWindows[window.fugueWindowID] == nil,
                      readAheadTranscripts[key].map({ now.timeIntervalSince($0.at) > Self.readAheadMaxAge }) ?? true,
                      tab.hasActiveAgent, let block = tab.agentOrFocusedBlock, isThisMacTerminal(block.block_id) else { continue }
                // Left with all it had: its terminal has written nothing since.
                if let outputSeq = left[key], outputSeq == block.output_seq { continue }
                if let miss = readAheadMisses[key], miss.blockID == block.block_id,
                   miss.group == block.foreground_group, miss.output == block.output_seq,
                   now.timeIntervalSince(miss.at) < 15 { continue }
                work.append((key, block))
            }
        }
        // Tabs that are gone.
        for key in readAheadTranscripts.keys where !listed.contains(key) {
            readAheadTranscripts.removeValue(forKey: key)
        }
        for key in readAheadMisses.keys where !listed.contains(key) {
            readAheadMisses.removeValue(forKey: key)
        }
        guard !work.isEmpty else { return }
        let batch = Array(work.prefix(Self.readAheadLimit))
        readAheadTask = Task { @MainActor [weak self] in
            defer { self?.readAheadTask = nil }
            for (key, block) in batch {
                let began = Date()
                let read = await Task.detached(priority: .utility) {
                    DeckLocalTrackAReader.readingQuickly {
                        DeckLocalTrackAReader.extractTranscript(block: block, capturedPlain: "").transcript
                    }
                }.value
                guard let self, !Task.isCancelled else { return }
                // Only the agent's own log: a terminal screen read without its screen is nothing.
                guard read.source.hasPrefix("track_a"), !read.turns.isEmpty else {
                    self.readAheadMisses[key] = (block.block_id, block.foreground_group, block.output_seq, now)
                    self.readAheadTranscripts.removeValue(forKey: key)
                    continue
                }
                self.readAheadMisses.removeValue(forKey: key)
                self.readAheadTranscripts[key] = (read, began)
            }
        }
    }

    /// The selected tab's conversation from the end of its agent's log only, for a tab with
    /// nothing to show yet: the usual read (`refreshActiveBlockDetails`) then brings the rest.
    func showQuickReadIfNothingShown(block: DeckBlockSnapshot) async {
        guard activeTranscript == nil, let threadKey = activeThreadKey else { return }
        let read = await Task.detached(priority: .userInitiated) {
            DeckLocalTrackAReader.readingQuickly {
                DeckLocalTrackAReader.extractTranscript(block: block, capturedPlain: "").transcript
            }
        }.value
        guard activeTranscript == nil, activeThreadKey == threadKey, selectedBlock?.block_id == block.block_id,
              read.source.hasPrefix("track_a"), !read.turns.isEmpty else { return }
        activeTranscript = withSentImages(screenedFreshConversation(read), threadKey: threadKey)
    }
}

/// A tab's conversation as the tab was left (`DeckStore.leftTranscripts`).
struct DeckLeftTranscript {
    let key: String
    let transcript: DeckStructuredTranscript
    let at: Date
    /// How much the agent's terminal had written then, nil when that is not known.
    let outputSeq: UInt64?
    /// About what the turns take in memory.
    let bytes: Int
}
