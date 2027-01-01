import AppKit
import Foundation

/// A prompt typed into a terminal tab. The agent writes it to its conversation only when it takes
/// it up, which can be seconds later, or minutes while it is busy; until then Deck shows it itself.
public struct DeckPendingPrompt: Equatable, Sendable {
    /// The id of a prompt sent while the agent was busy (working, or with prompts waiting): it
    /// takes effect only after the agent's current step, and the conversation says so.
    public static let queuedIDPrefix = "deck-pending-q-"
    /// The id of a prompt currently shown in the agent's own live terminal queue (e.g. Cursor's
    /// `┌─ follow-ups ───┐` banner): displays the same "排队中" indicator and reflects live edits.
    public static let terminalQueuedIDPrefix = "deck-queued-"

    public static func isQueuedTurnID(_ id: String) -> Bool {
        id.hasPrefix(queuedIDPrefix) || id.hasPrefix(terminalQueuedIDPrefix)
    }

    /// Changes once at most: a prompt sent to an agent that looked idle and turned out to wait
    /// behind its step takes a queued id (`markPromptsQueuedAfterAll`).
    public internal(set) var id: String
    public let text: String
    public internal(set) var sentAt: Date
    /// The user turns the conversation already had when it was sent, and the earlier turns
    /// loaded since (加载更早的记录).
    var knownTurnIDs: Set<String>
    /// Prompts sent before it that the agent had not taken up yet: their turns arrive first.
    let ahead: Int
    /// The agent's log it was typed into (`DeckStore.conversationLog(of:)`), nil when the
    /// conversation had none yet.
    var conversation: String? = nil
    /// The images pasted with it, shown in its bubble until the agent's copy takes over.
    public var images: [DeckTurnImage] = []
    /// The composer's content it was sent from, put back there when the prompt is edited
    /// (`DeckStore+PromptEdit`). Nil for one not sent from the composer.
    var draft: DeckPromptDraft? = nil

    /// The bubble the conversation shows for it.
    public var turn: DeckTranscriptTurn {
        DeckTranscriptTurn(id: id, kind: .user, text: text, images: images)
    }
}

/// A prompt sent from the composer while its conversation is still being made: an agent being
/// started in a tab, or a thread being created on the App-Server. It shows at once where it was
/// sent from, and follows to the conversation it goes to, until that conversation shows it
/// itself (`noteFirstPrompt` for a terminal tab, the thread's own turn on the App-Server).
/// Without it the composer emptied and nothing showed for the seconds the agent took to start,
/// which read as a failed send (user report 2026-12-13).
public struct DeckOutgoingPrompt: Equatable, Sendable {
    /// Also the id of the waiting prompt it becomes (`noteFirstPrompt`): the same row stays.
    public let id: String
    public let text: String
    public var images: [DeckTurnImage] = []
    /// The composer whose conversation shows it (`DeckStore.activeComposerKey`).
    public var composerKey: String
    public let sentAt: Date

    /// A send whose end never came does not leave its bubble for good.
    public static let showFor: TimeInterval = 120

    public var turn: DeckTranscriptTurn {
        DeckTranscriptTurn(id: id, kind: .user, text: text, images: images)
    }
}

/// The composer's `@` file list and `/` command list, and the prompts it has sent.
extension DeckStore {
    // MARK: - A prompt on its way to a conversation being made

    /// The bubble of the prompt on its way, when the conversation shown is the one it belongs in.
    public var shownOutgoingTurn: DeckTranscriptTurn? {
        guard let outgoing = outgoingPrompt, outgoing.composerKey == activeComposerKey,
              Date().timeIntervalSince(outgoing.sentAt) < DeckOutgoingPrompt.showFor else { return nil }
        return outgoing.turn
    }

    /// Shows `text` as sent, in the conversation shown now. A command is not a message.
    @discardableResult
    func showOutgoingPrompt(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.hasPrefix("/"), !trimmed.isEmpty || hasPromptImages(for: trimmed) else { return nil }
        let outgoing = DeckOutgoingPrompt(
            id: "deck-pending-\(UUID().uuidString)", text: trimmed, images: promptTurnImages(for: trimmed),
            composerKey: activeComposerKey, sentAt: Date()
        )
        outgoingPrompt = outgoing
        scrollToBottomTrigger &+= 1
        return outgoing.id
    }

    /// The conversation the send has just opened (its tab, selected) shows the bubble from now.
    func followOutgoingPrompt(_ id: String?) {
        guard let id, outgoingPrompt?.id == id else { return }
        outgoingPrompt?.composerKey = activeComposerKey
    }

    /// The send of bubble `id` is over: its conversation shows the prompt itself, or it failed.
    func endOutgoingPrompt(_ id: String?) {
        guard let id, outgoingPrompt?.id == id else { return }
        outgoingPrompt = nil
    }

    /// Ends the bubble shown for `text`, and returns its id for the waiting prompt that takes
    /// its place.
    func takeOutgoingPrompt(text: String) -> String? {
        guard let outgoing = outgoingPrompt, outgoing.text == text.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        outgoingPrompt = nil
        return outgoing.id
    }

    /// The first prompt of an agent just started in tab `threadKey`, shown as sent from the
    /// moment the tab is known: the agent takes seconds to start, take the prompt and write it
    /// to its log, and only then did the conversation show it. It is never "排队中": the agent
    /// has nothing ahead of it. `id`: the bubble shown for it so far (`DeckOutgoingPrompt`).
    /// `onCommandLine`: the agent started with it, and may have it in its log by now (a registered
    /// command is seen running before its tab is shown): that turn is the prompt, not one before it.
    @discardableResult
    func noteFirstPrompt(_ text: String, images: [DeckTurnImage], threadKey: String, id: String?, onCommandLine: Bool = false) -> String? {
        guard !text.hasPrefix("/") else { return nil }
        // What the tab shows now may still be the agent that ran there before: its turns are no
        // delivery of this prompt, and its log is not the conversation the prompt goes into.
        let shown = activeThreadKey == threadKey ? activeTranscript : nil
        var prompt = DeckPendingPrompt(
            id: id ?? "deck-pending-\(UUID().uuidString)",
            text: text,
            sentAt: Date(),
            knownTurnIDs: Self.userTurnIDs(in: shown),
            ahead: 0,
            conversation: nil,
            images: images
        )
        if onCommandLine, let turns = shown?.turns.filter({ $0.kind == .user }),
           let taken = DeckPendingPromptMatch.turnWithContent(of: prompt, in: turns) {
            prompt.knownTurnIDs.remove(taken)
        }
        pendingPromptsByThread[threadKey, default: []].append(prompt)
        scrollToBottomTrigger &+= 1
        return prompt.id
    }

    /// Whether files on this Mac can go with the prompt: its agent is on this Mac, or on a
    /// connected remote host whose server keeps them (`DeckStore+RemoteAttachments.swift`).
    public var composerTakesAttachments: Bool {
        composerAttachmentHostID.map { attachmentRefusal(hostID: $0) == nil } ?? true
    }

    /// Adds pasted, dropped or picked files to the prompt. Returns false (nothing attached) when
    /// the conversation's host takes none; the caller then lets the paste through as text.
    @discardableResult
    public func attachFiles(_ chips: [DeckContextChip]) -> Bool {
        guard !chips.isEmpty else { return false }
        let host = composerAttachmentHostID
        if let refusal = host.flatMap({ attachmentRefusal(hostID: $0) }) {
            showToast(refusal.localizedDescription)
            return false
        }
        let key = activeComposerKey
        var list = contextChipsByThread[key] ?? []
        let added = chips.filter { chip in !list.contains(where: { $0.id == chip.id }) }
        guard !added.isEmpty else { return true }
        list.append(contentsOf: added)
        contextChipsByThread[key] = list
        if let host { added.forEach { uploadAttachment($0, hostID: host, composerKey: key) } }
        composerFocusRequest &+= 1
        return true
    }

    /// ⌘V or a drop in the composer: files or image data on `pasteboard` become attachments.
    /// False when it holds only text, which the text view then pastes as usual.
    public func attachFromPasteboard(_ pasteboard: NSPasteboard) -> Bool {
        guard let chips = DeckAttachments.chips(from: pasteboard), !chips.isEmpty else { return false }
        return attachFiles(chips)
    }

    /// The workspace the composer refers to, when it is on this Mac. A remote host's files are
    /// listed one folder at a time by the Files tab; there is no index for them.
    public var composerLocalRoot: String? {
        guard effectiveComposerIsLocal else { return nil }
        let cwd = effectiveComposerCwd
        guard !cwd.isEmpty, FileManager.default.fileExists(atPath: cwd) else { return nil }
        return cwd
    }

    /// Paths changed in the active workspace, for the `@` list and the + menu.
    public var composerChangedPaths: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for path in parsedDiffFiles.map(\.path) + activeGitStatus.files.map(\.path) where seen.insert(path).inserted {
            result.append(path)
        }
        return result
    }

    /// What `@` can reference: the indexed workspace on this Mac, or the folder open in the Files
    /// tab elsewhere. Reading it asks for a fresh index when the one at hand is a few seconds old;
    /// views re-read it when `mentionIndexVersion` moves.
    public func composerMentionEntries() -> [DeckMentionEntry] {
        _ = mentionIndexVersion
        guard let root = composerLocalRoot else {
            return workspaceListing.entries.map { DeckMentionEntry(path: $0.is_dir ? $0.rel_path + "/" : $0.rel_path) }
        }
        let cached = mentionIndexByRoot[root]
        if cached.map({ Date().timeIntervalSince($0.built) > 20 }) ?? true {
            refreshMentionIndex(root: root)
        }
        return cached?.entries ?? []
    }

    /// The `@` list for a query: the best matches, changed and recently used files lifted.
    public func composerMentionMatches(query: String) -> [DeckMentionEntry] {
        let entries = composerMentionEntries()
        let changed = composerChangedPaths
        let key = [query, composerLocalRoot ?? workspaceListing.root, String(mentionIndexVersion), String(entries.count),
                   changed.joined(separator: "\u{1}"), recentMentionPaths.joined(separator: "\u{1}")].joined(separator: "\u{2}")
        if let memo = mentionRankMemo, memo.key == key { return memo.result }
        let result = DeckMentionIndex.rank(query: query, entries: entries, changed: changed, recent: recentMentionPaths)
        mentionRankMemo = (key, result)
        return result
    }

    private func refreshMentionIndex(root: String) {
        guard mentionIndexBuilding.insert(root).inserted else { return }
        Task.detached(priority: .utility) { [weak self] in
            let entries = DeckMentionIndex.build(root: root)
            guard let store = self else { return }
            await store.finishMentionIndex(root: root, entries: entries)
        }
    }

    private func finishMentionIndex(root: String, entries: [DeckMentionEntry]) {
        mentionIndexBuilding.remove(root)
        let changed = mentionIndexByRoot[root]?.entries != entries
        mentionIndexByRoot[root] = (Date(), entries)
        if changed { mentionIndexVersion &+= 1 }
    }

    /// The CLI whose `/` commands the composer offers. A Cursor tab is told by its agent's name too,
    /// whichever preset it was filed under (Cursor's CLI calls itself "Grok Build").
    public var composerCLI: DeckComposerCLI {
        let agent = effectiveComposerAgent
        guard pendingAgentSwitch == nil, activePendingTab == nil, hasActiveThread, selectedAppServerThread == nil else {
            return DeckComposerCLI(preset: agent)
        }
        return DeckComposerCLI(preset: agent, agentName: activeThreadAgentName)
    }

    /// The `/` commands for the agent in the composer. The agent's own commands and skills (Claude
    /// Code's, Cursor's) come from the last read of the workspace's files; they join the list when
    /// the first read lands.
    public var composerCommands: [DeckComposerCommand] {
        let cli = composerCLI
        let isAppServer = effectiveComposerIsAppServer && hasActiveThread
        return DeckComposerCommandCatalog.commands(
            cli: cli,
            isAppServer: isAppServer,
            custom: customComposerCommands(cli: cli, root: composerLocalRoot)
        )
    }

    /// The agent's own commands and skills for a workspace on this Mac (none for a remote host's),
    /// as last read. A read older than 30 seconds is redone off the main thread.
    func customComposerCommands(cli: DeckComposerCLI, root: String?) -> [DeckComposerCommand] {
        _ = composerCommandsVersion
        guard let root, cli.readsCustomCommands else { return [] }
        let key = "\(cli.rawValue)|\(root)"
        let cached = customCommandsByKey[key]
        if cached.map({ Date().timeIntervalSince($0.built) > 30 }) ?? true {
            readCustomCommands(cli: cli, root: root, key: key)
        }
        return cached?.commands ?? []
    }

    private func readCustomCommands(cli: DeckComposerCLI, root: String, key: String) {
        guard customCommandsReading.insert(key).inserted else { return }
        let home = NSHomeDirectory()
        Task.detached(priority: .userInitiated) { [weak self] in
            let commands = DeckComposerCommandCatalog.scanCustomCommands(cli: cli, cwd: root, home: home)
            guard let store = self else { return }
            await store.finishCustomCommands(key: key, commands: commands)
        }
    }

    private func finishCustomCommands(key: String, commands: [DeckComposerCommand]) {
        customCommandsReading.remove(key)
        let changed = customCommandsByKey[key]?.commands != commands
        customCommandsByKey[key] = (Date(), commands)
        if changed { composerCommandsVersion &+= 1 }
    }

    /// Runs a command Deck carries out itself. Commands typed to the agent go through the draft.
    public func runComposerCommand(_ command: DeckComposerCommand) {
        let thread = selectedAppServerThread
        switch command.action {
        case .insert:
            return
        case .compactThread:
            guard let thread else { return }
            Task { await compactAppServerThread(provider: thread.provider, threadID: thread.threadID) }
        case .forkThread:
            guard let thread else { return }
            Task { await forkAppServerThread(provider: thread.provider, threadID: thread.threadID) }
        case .newThread:
            beginDraft(hostID: effectiveComposerHostID, cwd: effectiveComposerCwd, agent: effectiveComposerAgent)
        }
        setDraftText("", for: activeComposerKey)
    }

    // MARK: - Prompts sent to a terminal tab

    /// Long enough for an agent busy with a long step to take a queued prompt up.
    static let pendingPromptTimeout: TimeInterval = 600

    /// The prompts of a tab its agent has not written to `transcript` yet. One counts as written
    /// once a turn new since it was sent has its content, or a later prompt was written, or a new
    /// turn that is no prompt's came after it (`DeckPendingPromptMatch`). Turn ids, not counts:
    /// the parsed conversation is a window that drops its oldest turns.
    /// A prompt typed into another conversation than the one shown is not waiting in it: the
    /// agent took it up there, or it went with that conversation. `/clear` (or `/new`, `/resume`)
    /// typed in the terminal starts or opens another log, and a prompt sent from Deck before kept
    /// showing over the new conversation, its answer gone with the old one (QA 2026-12-07, Codex).
    public func undeliveredPrompts(for threadKey: String, in transcript: DeckStructuredTranscript?) -> [DeckPendingPrompt] {
        guard let pending = pendingPromptsByThread[threadKey], !pending.isEmpty else { return [] }
        let shownLog = Self.conversationLog(of: transcript)
        let turns = transcript?.turns ?? []
        let terminalQueuedTurns = turns.filter { $0.id.hasPrefix(DeckPendingPrompt.terminalQueuedIDPrefix) }
        let hasLiveTerminalQueue = !terminalQueuedTurns.isEmpty
        let now = Date()
        let open = pending.filter { prompt in
            guard now.timeIntervalSince(prompt.sentAt) < Self.pendingPromptTimeout else { return false }
            if let sentTo = prompt.conversation, let shownLog, shownLog != sentTo { return false }
            // Once Cursor's live `follow-ups` queue banner is visible on screen, it is the single
            // source of truth for queued messages (including any edits or deletions made in the
            // terminal). Yield any optimistic queued prompt that has already reached the terminal
            // or matches one of the live queued items so Deck never shows stale duplicates.
            if hasLiveTerminalQueue && prompt.id.hasPrefix(DeckPendingPrompt.queuedIDPrefix) {
                if DeckPendingPromptMatch.turnWithContent(of: prompt, in: terminalQueuedTurns) != nil {
                    return false
                }
                if now.timeIntervalSince(prompt.sentAt) >= 1.2 {
                    return false
                }
            }
            return true
        }
        return DeckPendingPromptMatch.match(open, turns: turns).waiting
    }

    /// The selected conversation's activity as the composer acts on it (the stop button, Esc):
    /// the tab's, except that an agent whose own turn is over, with only background work left
    /// (Claude Code's "Waiting for N background agents to finish", or a turn ended with a shell
    /// still running), is not working. Claude Code's own input box takes a prompt then and starts
    /// a turn with it at once: in its log (2.1.339) a prompt typed after a `turn_duration` with
    /// `pendingBackgroundAgentCount` starts its turn right away, never queued. So the composer
    /// shows the send button, and the stop button only while the agent itself works.
    public var activeComposerActivity: DeckActivityState {
        let activity = activeThreadKey.flatMap { threadActivityByKey[$0] } ?? activeTranscript?.activity ?? .idle
        guard activity == .working, let key = activeThreadKey else { return activity }
        return ownTurnRestsOnBackgroundWork(threadKey: key, transcript: activeTranscript) ? .idle : activity
    }

    /// Whether the agent of `threadKey` (the selected tab: only its background work is known) has
    /// its own turn over and only background work running, with no prompt from Deck on its way.
    /// A prompt Deck holds back for a model switch is not on its way: it is not typed yet.
    func ownTurnRestsOnBackgroundWork(threadKey: String, transcript: DeckStructuredTranscript?) -> Bool {
        guard threadKey == activeThreadKey else { return false }
        // The server says so for its terminals (`working.sub`, the background's phase).
        let serverSaysSo = serverActivityByKey[threadKey]?.working?.sub == .background_only
        let rests = serverSaysSo || activeBackgroundWork?.replacesWorking == true
        guard rests else { return false }
        // A prompt sent and not in its log yet: the agent is taking it up.
        return undeliveredPrompts(for: threadKey, in: transcript).allSatisfy { heldPromptIDs.contains($0.id) }
    }

    /// `replacing`: the id of the bubble shown for this prompt while it was held for a model /
    /// effort switch (`sendComposerMessage`). As it is typed, that bubble becomes the sent prompt
    /// in its place among those waiting, matched from now on: it shows once, and does not leave
    /// the conversation between the switch and the prompt. It keeps its id (its row) unless it no
    /// longer waits behind the agent's step ("排队中"), or starts to.
    /// `agentBusy`: whether the agent was in a turn of its own when the prompt set out
    /// (`agentIsBusy`, asked before the tab's server was told of the prompt); nil asks now.
    /// Returns the noted prompt's id; nil for a command, which is not noted.
    @discardableResult
    func notePendingPrompt(_ text: String, images: [DeckTurnImage] = [], threadKey: String, transcript: DeckStructuredTranscript?,
                           replacing heldID: String? = nil, agentBusy: Bool? = nil, draft: DeckPromptDraft? = nil) -> String? {
        // A command is not a message of the conversation; the agent acts on it instead.
        guard !text.hasPrefix("/") else { return nil }
        var waiting = undeliveredPrompts(for: threadKey, in: transcript)
        let heldIndex = heldID.flatMap { id in waiting.firstIndex { $0.id == id } }
        let ahead = heldIndex ?? waiting.count
        let busy = ahead > 0 || (agentBusy ?? agentIsBusy(threadKey: threadKey, transcript: transcript))
        // Typed now: no longer held back (and, like a prompt not noted yet, not counted above).
        if let heldID { heldPromptIDs.remove(heldID) }
        var id = busy ? "\(DeckPendingPrompt.queuedIDPrefix)\(UUID().uuidString)" : "deck-pending-\(UUID().uuidString)"
        if let heldIndex, waiting[heldIndex].id.hasPrefix(DeckPendingPrompt.queuedIDPrefix) == busy { id = waiting[heldIndex].id }
        let log = Self.conversationLog(of: transcript)
        let prompt = DeckPendingPrompt(
            id: id,
            text: text,
            sentAt: Date(),
            knownTurnIDs: Self.userTurnIDs(in: transcript),
            ahead: ahead,
            conversation: (log?.isEmpty ?? true) ? nil : log,
            images: images,
            draft: draft
        )
        if let heldIndex { waiting[heldIndex] = prompt } else { waiting.append(prompt) }
        pendingPromptsByThread[threadKey] = waiting
        return id
    }

    /// The agent of `threadKey` is in a turn of its own: a prompt typed now waits for its step
    /// to end ("排队中"). Not while Claude Code waits only on background work, when it starts a
    /// turn with the prompt at once.
    ///
    /// Asked before the tab's server is told a prompt is coming (`notifyPromptSent`): the server
    /// then holds the tab working for that very prompt, and asked afterwards every prompt sent to
    /// an idle agent was "排队中" until the agent logged it (user report 2026-12-13).
    func agentIsBusy(threadKey: String, transcript: DeckStructuredTranscript?) -> Bool {
        (threadActivityByKey[threadKey] ?? transcript?.activity) == .working
            && !ownTurnRestsOnBackgroundWork(threadKey: threadKey, transcript: transcript)
    }

    /// How long a prompt sent to an agent that looked idle may stay out of its log before it is
    /// taken to be queued after all, where the tab's server tells its hold for a sent prompt
    /// (`working.sub` `pending_prompt`) from the agent's own work. An agent that takes a prompt
    /// logs it within a second or two.
    nonisolated(unsafe) static var queuedAfterAllWait: TimeInterval = 3
    /// The same where only Deck holds the tab working for the prompt (`sentPromptStartWait`):
    /// working after that hold has ended is the agent's own word.
    nonisolated(unsafe) static var queuedAfterAllWaitUnderDecksHold: TimeInterval = 12

    /// A prompt sent when the agent looked idle carries no "排队中". Should it still be out of
    /// the agent's log a while later with the agent in a turn of its own (it was busy after all:
    /// a turn started in the terminal, another client's prompt), it says so from then on.
    func markPromptsQueuedAfterAll(_ waiting: [DeckPendingPrompt], threadKey: String, transcript: DeckStructuredTranscript) -> [DeckPendingPrompt] {
        guard waiting.contains(where: { !DeckPendingPrompt.isQueuedTurnID($0.id) }),
              (threadActivityByKey[threadKey] ?? transcript.activity) == .working else { return waiting }
        let wait: TimeInterval
        if let server = serverActivityByKey[threadKey] {
            // Held for the prompt itself, or only background work: not a step the prompt waits for.
            guard let sub = server.working?.sub, sub != .pending_prompt, sub != .background_only else { return waiting }
            wait = Self.queuedAfterAllWait
        } else {
            guard !(threadKey == activeThreadKey && activeBackgroundWork?.replacesWorking == true) else { return waiting }
            wait = Self.queuedAfterAllWaitUnderDecksHold
        }
        let now = Date()
        return waiting.map { prompt in
            guard !DeckPendingPrompt.isQueuedTurnID(prompt.id), !heldPromptIDs.contains(prompt.id),
                  now.timeIntervalSince(prompt.sentAt) >= wait else { return prompt }
            var queued = prompt
            queued.id = "\(DeckPendingPrompt.queuedIDPrefix)\(UUID().uuidString)"
            return queued
        }
    }

    /// Forgets the prompts of a tab its agent has written, as `transcript` (just read) shows.
    /// Kept, a prompt delivered into a conversation came back as waiting once the tab showed
    /// another, newer conversation without it (`/clear` typed in the terminal).
    func pruneDeliveredPrompts(threadKey: String, transcript: DeckStructuredTranscript) {
        guard let pending = pendingPromptsByThread[threadKey], !pending.isEmpty else {
            agentQueueDeliveries.removeValue(forKey: threadKey)
            return
        }
        let open = undeliveredPrompts(for: threadKey, in: transcript)
        // Deck's prompts in the agent's own queue that are still waiting.
        if let queued = agentQueueDeliveries[threadKey] {
            let kept = queued.intersection(open.map { Self.queueKey($0.text) })
            agentQueueDeliveries[threadKey] = kept.isEmpty ? nil : kept
        }
        let waiting = markPromptsQueuedAfterAll(open, threadKey: threadKey, transcript: transcript)
        guard waiting != pending else { return }
        // By the ids they were sent under: one marked queued just now is still waiting.
        let waitingIDs = Set(open.map(\.id))
        for (turnID, images) in Self.handOverImages(of: pending.filter { !waitingIDs.contains($0.id) }, to: transcript) {
            sentImagesByTurn["\(threadKey)|\(turnID)"] = images
        }
        pendingPromptsByThread[threadKey] = waiting.isEmpty ? nil : waiting
    }

    /// `transcript` with the images Deck sent put back into the agent's turns that show none
    /// (`sentImagesByTurn`).
    func withSentImages(_ transcript: DeckStructuredTranscript, threadKey: String) -> DeckStructuredTranscript {
        guard !sentImagesByTurn.isEmpty else { return transcript }
        var out = transcript
        for index in out.turns.indices where out.turns[index].kind == .user && out.turns[index].images.isEmpty {
            if let images = sentImagesByTurn["\(threadKey)|\(out.turns[index].id)"] { out.turns[index].images = images }
        }
        return out
    }

    /// An App-Server thread read again: a prompt Deck sent whose images the server does not
    /// name in a form Deck can show (TRAE's upload keys, a deleted temporary file after Deck
    /// restarted) keeps the images its bubble showed (same id, or the optimistic `user-` turn
    /// with the same text).
    nonisolated static func carryingSentImages(into fresh: DeckStructuredTranscript, from shown: DeckStructuredTranscript?) -> DeckStructuredTranscript {
        guard let shown else { return fresh }
        var withImages = shown.turns.filter { $0.kind == .user && !$0.images.isEmpty }
        guard !withImages.isEmpty else { return fresh }
        var out = fresh
        for index in out.turns.indices where out.turns[index].kind == .user && out.turns[index].images.isEmpty {
            let turn = out.turns[index]
            let text = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let match = withImages.firstIndex(where: {
                $0.id == turn.id || ($0.id.hasPrefix("user-") && $0.text.trimmingCharacters(in: .whitespacesAndNewlines) == text)
            }) else { continue }
            out.turns[index].images = withImages.remove(at: match).images
        }
        return out
    }

    /// The agent wrote `delivered` to its conversation: each one's images, as the agent keeps
    /// them, take over from the copies Deck showed in the prompt's bubble. The agent may have
    /// re-encoded an image (Claude Code does), so its copy can have another hash: until it is
    /// decoded, the one already decoded shows in its place, and the bubble does not blink.
    ///
    /// Returns the agent's turns that show no image although the prompt had some (TRAE logs only
    /// an upload key), with the images Deck sent: they stay in the bubble.
    @discardableResult
    nonisolated static func handOverImages(of delivered: [DeckPendingPrompt], to transcript: DeckStructuredTranscript) -> [String: [DeckTurnImage]] {
        var claimed = Set<String>()
        var kept: [String: [DeckTurnImage]] = [:]
        let matched = DeckPendingPromptMatch.match(delivered, turns: transcript.turns).turnByPrompt
        for prompt in delivered where !prompt.images.isEmpty {
            let fresh = transcript.turns.filter { $0.kind == .user && !prompt.knownTurnIDs.contains($0.id) && !claimed.contains($0.id) }
            let own = matched[prompt.id].flatMap { id in fresh.first { $0.id == id } }
            if let turn = own.flatMap({ $0.images.count == prompt.images.count ? $0 : nil })
                ?? fresh.first(where: { $0.images.count == prompt.images.count }) {
                claimed.insert(turn.id)
                for (sent, logged) in zip(prompt.images, turn.images) where sent.hash != logged.hash {
                    DeckTurnImages.shared.setStandIn(sent.hash, for: logged.hash)
                }
            } else if let turn = own.flatMap({ $0.images.isEmpty ? $0 : nil })
                        ?? fresh.first(where: { $0.images.isEmpty && DeckTurnImages.placeholderCount(in: $0.text) == prompt.images.count }) {
                claimed.insert(turn.id)
                kept[turn.id] = prompt.images
            }
        }
        return kept
    }

    /// The agent's log a conversation is read from ("" for one the agent has not written yet),
    /// nil when it is not read from a log (the terminal screen, an App-Server thread).
    static func conversationLog(of transcript: DeckStructuredTranscript?) -> String? {
        guard let transcript, transcript.source.hasPrefix("track_a") else { return nil }
        return transcript.source_path ?? ""
    }

    /// The prompt never reached the terminal: it is no longer shown as sent (the error is).
    func dropPendingPrompt(sequence: String, threadKey: String?) {
        let text = sequence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let threadKey, var pending = pendingPromptsByThread[threadKey],
              let index = pending.lastIndex(where: {
                  $0.text.trimmingCharacters(in: .whitespacesAndNewlines) == text
              }) else { return }
        pending.remove(at: index)
        pendingPromptsByThread[threadKey] = pending.isEmpty ? nil : pending
    }

    /// Drops the pending prompt `id` from the thread; the thread's list goes with its last one, as
    /// `dropPendingPrompt` leaves it.
    func dropPendingPrompt(id: String, threadKey: String) {
        guard var pending = pendingPromptsByThread[threadKey] else { return }
        pending.removeAll { $0.id == id }
        pendingPromptsByThread[threadKey] = pending.isEmpty ? nil : pending
    }

    private static func userTurnIDs(in transcript: DeckStructuredTranscript?) -> Set<String> {
        // A slash command is never a pending prompt (they are not echoed), so its turn must not
        // count as one delivered, also when it carried a prompt and shows as the user's message;
        // a shell command typed into a plain terminal tab is.
        Set((transcript?.turns ?? []).filter { ($0.kind == .user || $0.kind == .command) && !$0.text.hasPrefix("/") }.map(\.id))
    }
}
