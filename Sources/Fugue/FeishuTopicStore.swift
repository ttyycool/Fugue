import Foundation
import FugueCodingAgents
import FugueFoundation
import os
import FugueControlProtocol

/// A group chat in flat layout bound to one terminal pane: every message to the bot in that group
/// goes to the pane, and the pane's output streams into the group as ordinary messages. A group has
/// at most one pane and a pane at most one group; the binding outlives the agent running in the pane.
struct FeishuGroupBinding: Codable, Equatable, Sendable {
    var chatID: String
    var chatName: String
    var paneID: UUID
    var boundAt: Date
    /// The session name auto-renaming last saw for this group; a later, different name renames it.
    var observedSessionName: String? = nil
    /// The name auto-renaming expects the group to have: the one it last gave it, or the one it found
    /// on its first look. A live name that differs means a member renamed the group.
    var expectedChatName: String? = nil
    /// Set once a member renamed the group or the bot may not rename it: auto-renaming stops.
    var autoRenameStopped: Bool? = nil
    /// The last coding agent observed in this group's bound tab (`FeishuLauncherAgent.rawValue`),
    /// migrated across pane restarts so relaunching after exits or restarts keeps the tab's agent
    /// even without a resumable session ID.
    var lastAgent: String? = nil
    /// `FeishuTopicBinding.agentOwnSetup` of that agent, for when its topic is gone.
    var agentOwnSetup: Bool? = nil
}

/// The routes fugue-server needs to type a Feishu reply into the right terminal. The server owns
/// the Feishu connection, but the topics are this app's: without these routes it does not know
/// which terminal a reply in a topic is for.
enum FeishuServerTopicRoutes {
    /// One route per bound pane the server hosts (`serverBlockID` is nil for any other pane, such
    /// as a remote host's), listing every message id of its topic. An id two topics claim goes to
    /// the topic it is a root of, or to neither.
    static func routes(
        for bindings: [UUID: FeishuTopicBinding],
        serverBlockID: (UUID) -> String?
    ) -> [ServerFeishuTopicRouteDTO] {
        let ordered = bindings.values.sorted { $0.paneID.uuidString < $1.paneID.uuidString }
        var blocks: [UUID: String] = [:]
        var claims: [String: [UUID]] = [:]
        for binding in ordered {
            guard let block = serverBlockID(binding.paneID)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !block.isEmpty else { continue }
            blocks[binding.paneID] = block
            for id in binding.routableMessageIDs {
                claims[id, default: []].append(binding.paneID)
            }
        }
        var owner: [String: UUID] = [:]
        for (id, panes) in claims {
            if panes.count == 1 {
                owner[id] = panes[0]
                continue
            }
            let roots = panes.filter { bindings[$0]?.allRootMessageIDs.contains(id) == true }
            if roots.count == 1 { owner[id] = roots[0] }
        }
        return ordered.compactMap { binding in
            guard let block = blocks[binding.paneID] else { return nil }
            let ids = binding.routableMessageIDs.filter { owner[$0] == binding.paneID }
            return ids.isEmpty ? nil : ServerFeishuTopicRouteDTO(block_id: block, message_ids: ids)
        }
    }
}

/// Where one terminal pane's Feishu topics open, set from the CLI (`fugue window new --feishu-chat`,
/// `fugue feishu route`). Each agent session in the pane gets its own topic in this group instead
/// of the default target; many panes may route to one group. The route outlives the agent running
/// in the pane, follows the pane across app restarts, and ends when the pane closes.
struct FeishuPaneRoute: Codable, Equatable, Sendable {
    var chatID: String
    var chatName: String
    /// The group's `chat_mode` when the route was set (`group` or `topic`), if Feishu reported it.
    var chatMode: String? = nil
    var paneID: UUID
    var routedAt: Date
}

/// Default Feishu group for new tabs created inside a workspace session (group).
/// Persisted on the session across app restarts via `SessionRestoreSnapshot.Session`.
struct FeishuGroupDefaultRoute: Codable, Equatable, Sendable {
    var chatID: String
    var chatName: String
    var chatMode: String? = nil

    var displayName: String {
        let trimmed = chatName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? chatID : trimmed
    }
}

struct FeishuTopicBinding: Codable, Equatable, Identifiable {
    var paneID: UUID
    var blockID: String
    var rootMessageID: String
    var streamingMessageID: String
    var workspaceName: String
    var tabTitle: String
    var agentName: String
    var displayPath: String
    var activityState: FeishuAgentActivityState
    var lastSignature: String
    var lastUpdatedAt: Date
    var viewOptions: FeishuCardViewOptions? = nil
    var pendingTurnPrompt: String? = nil
    var previousTurnPromptBaseline: String? = nil
    var pendingTurnSentAt: Date? = nil
    var historicalCardIDs: [String]? = nil
    var chatID: String? = nil
    var chatType: String? = nil
    var turnLaunchCommand: String? = nil
    var notifyOpenID: String? = nil
    var pendingCompletionNotifyOpenID: String? = nil
    var pendingCompletionIsLocalTurn: Bool? = nil
    var pendingTurnStartedAt: Date? = nil
    var hasObservedTurnWorkingOrOutput: Bool? = nil
    var rootChatsByMessageID: [String: String]? = nil
    var rootChatTypesByMessageID: [String: String]? = nil
    var hasObservedForegroundAgent: Bool? = nil
    var launchedFromShellAt: Date? = nil
    var autoAssignedPaneLabel: String? = nil
    var lastSegmentIndex: Int? = nil
    var lastPendingPrompt: String? = nil
    var lastMentionOpenID: String? = nil
    /// Stable agent conversation identity (`<agent>:<sessionID>`) used to revive this exact Feishu
    /// topic when the user quits & relaunches Fugue or exits and resumes the same agent conversation.
    var agentSessionKey: String? = nil
    /// Layout (`FeishuSessionLayout` raw value) each root card was published with, keyed by root
    /// message ID. Roots recorded before layouts existed have no entry and read as `.topic`.
    var rootLayoutsByMessageID: [String: String]? = nil
    /// Scheduled task identifier (`FeishuScheduledTask.id`) when this topic was created by a scheduled task.
    var scheduledTaskID: String? = nil
    /// Optional explicit root card title (rendered from a schedule template or updated via `fugue feishu title`).
    var customTopicTitle: String? = nil
    /// Whether the topic's agent was started with an account or config folder that one Fugue starts
    /// would not have (`SessionRestoreSnapshot.Pane.ownSetup`); nil while that is not known. Once it
    /// has exited, no message starts it again then.
    var agentOwnSetup: Bool? = nil

    var id: UUID { paneID }

    /// Whether this topic binding was created by a scheduled task run.
    var isScheduledTaskTopic: Bool {
        !(scheduledTaskID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    /// Layout of the root that currently streams output.
    var activeLayout: FeishuSessionLayout { layout(forRoot: rootMessageID) }

    func layout(forRoot messageID: String) -> FeishuSessionLayout {
        FeishuSessionLayout.decoded(rootLayoutsByMessageID?[messageID])
    }

    func chatID(forRoot messageID: String) -> String? {
        let chat = rootChatsByMessageID?[messageID] ?? (messageID == rootMessageID ? chatID : nil)
        return chat?.isEmpty == false ? chat : nil
    }

    func chatType(forRoot messageID: String) -> String? {
        rootChatTypesByMessageID?[messageID] ?? (messageID == rootMessageID ? chatType : nil)
    }

    /// Every message id of this topic a reply may point at: its roots, its streaming card and its
    /// earlier cards (`matchesMessageID` accepts the same).
    var routableMessageIDs: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for candidate in allRootMessageIDs + [streamingMessageID] + (historicalCardIDs ?? []) {
            let id = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            if !id.isEmpty, seen.insert(id).inserted {
                result.append(id)
            }
        }
        return result
    }

    var allRootMessageIDs: [String] {
        var seen = Set<String>()
        var result: [String] = []
        let candidates = [rootMessageID]
            + Array((rootChatTypesByMessageID ?? [:]).keys).sorted()
            + Array((rootChatsByMessageID ?? [:]).keys).sorted()
        for candidate in candidates where !candidate.isEmpty {
            if seen.insert(candidate).inserted {
                result.append(candidate)
            }
        }
        return result
    }

    func matchesMessageID(_ candidate: String) -> Bool {
        guard !candidate.isEmpty else { return false }
        if rootMessageID == candidate || streamingMessageID == candidate {
            return true
        }
        if rootChatTypesByMessageID?[candidate] != nil || rootChatsByMessageID?[candidate] != nil {
            return true
        }
        return historicalCardIDs?.contains(candidate) == true
    }

    func isKnownRootMessageID(_ candidate: String) -> Bool {
        guard !candidate.isEmpty else { return false }
        if rootMessageID == candidate { return true }
        if rootChatTypesByMessageID?[candidate] != nil || rootChatsByMessageID?[candidate] != nil {
            return true
        }
        return historicalCardIDs?.first == candidate
    }

    mutating func recordRootThread(
        messageID: String,
        chatID: String?,
        chatType: String?,
        layout: FeishuSessionLayout
    ) {
        guard !messageID.isEmpty else { return }
        appendHistoricalCardID(messageID)
        var layoutMap = rootLayoutsByMessageID ?? [:]
        layoutMap[messageID] = layout.rawValue
        rootLayoutsByMessageID = layoutMap
        if let cid = chatID, !cid.isEmpty {
            var map = rootChatsByMessageID ?? [:]
            map[messageID] = cid
            rootChatsByMessageID = map
        }
        let cleanType: String
        if let chatType, !chatType.isEmpty {
            cleanType = chatType
        } else {
            cleanType = "p2p"
        }
        var typeMap = rootChatTypesByMessageID ?? [:]
        typeMap[messageID] = cleanType
        rootChatTypesByMessageID = typeMap
    }

    mutating func appendHistoricalCardID(_ cardID: String) {
        guard !cardID.isEmpty else { return }
        var list = historicalCardIDs ?? []
        if !list.contains(cardID) {
            list.append(cardID)
            if list.count > 256 {
                list.removeFirst(list.count - 256)
            }
            historicalCardIDs = list
        }
    }
}

struct FeishuSyncedPaneRevision: Equatable {
    let generation: UInt64
    let title: String
    let customLabel: String?
    let tabTitle: String
    let cwd: String
    let programName: String
    let foregroundGroup: Int32
    let oscActivityState: FeishuAgentActivityState
    let isClosed: Bool
    let trackAFilePath: String?
    let trackAFileStamp: AgentTranscriptFileStamp?

    init(
        generation: UInt64,
        title: String,
        customLabel: String?,
        tabTitle: String,
        cwd: String,
        programName: String,
        foregroundGroup: Int32,
        oscActivityState: FeishuAgentActivityState,
        isClosed: Bool,
        trackAFilePath: String? = nil,
        trackAFileStamp: AgentTranscriptFileStamp? = nil
    ) {
        self.generation = generation
        self.title = title
        self.customLabel = customLabel
        self.tabTitle = tabTitle
        self.cwd = cwd
        self.programName = programName
        self.foregroundGroup = foregroundGroup
        self.oscActivityState = oscActivityState
        self.isClosed = isClosed
        self.trackAFilePath = trackAFilePath
        self.trackAFileStamp = trackAFileStamp
    }
}

/// Card sends that failed in a row for one pane, and when the next one may be tried.
struct FeishuCardSendFailure: Equatable {
    /// The card whose patch failed last; nil when a new card could not be sent.
    var cardID: String?
    /// Failures in a row, of any kind; sets the wait before the next attempt.
    var attempts = 0
    /// How many of them were Feishu rejecting the patch of `cardID` outright.
    var rejections = 0
    var retryAt = Date.distantPast
}

/// Decision returned when evaluating a candidate Track A read against a cleared session.
enum FeishuClearedSessionDecision: Equatable, Sendable {
    /// Still pointing at the cleared session with no genuinely new user turn beyond the pre-clear
    /// baseline; drop the Track A read, transcript summary, and session key.
    case suppress
    /// Still suppressed (no post-clear turn), AND the file was atomically replaced or truncated
    /// with content still strictly within pre-clear history: re-anchor `(inode, offset)` so a
    /// subsequent genuine turn appended to the replaced file (even with identical prompt text)
    /// lifts cleanly via exact byte offset.
    case suppressAndReanchor(inode: UInt64, offset: UInt64)
    /// A brand-new session (different key and path) was observed; lift suppression completely.
    case liftNewSession
    /// The same session/file advanced to a genuinely new user turn starting at `prefixCutIndex`
    /// in the rendered Track A lines; lift suppression and baseline out `lines[..<prefixCutIndex]`.
    case liftSameSession(prefixCutIndex: Int)

    var isSuppressed: Bool {
        switch self {
        case .suppress, .suppressAndReanchor:
            return true
        case .liftNewSession, .liftSameSession:
            return false
        }
    }
}

/// Tracks the session identity, transcript path, and rendered Track A turn boundary captured
/// immediately BEFORE `/clear`, `/new`, or `/reset` is sent to the terminal.
///
/// Using the pre-clear rendered Track A lines (instead of raw file size) guarantees that:
/// - trailing metadata, error rows, or partial JSONL appends never falsely lift suppression;
/// - genuine new user turns appended to the same file (whether from Feishu or desktop, and even
///   if already completed idle before the first sync) lift suppression cleanly at the exact start
///   of the new turn without replaying earlier turns or swallowing the new turn;
/// - sessions with only a `sessionKey` (no file path) still unlock properly on a new user turn.
struct FeishuClearedSessionSuppression: Equatable, Sendable {
    var sessionKey: String?
    var transcriptPath: String?
    var baselineTrackALines: [String]
    /// Exact `(inode, size)` of `transcriptPath` captured at `/clear` time when backed by a disk
    /// JSONL file, so post-clear turn boundaries are verified against reader byte offsets rather
    /// than rendered text alone.
    var baselineFileInode: UInt64? = nil
    var baselineCommittedOffset: UInt64? = nil
    var clearedAt: Date

    /// Returns true if `candidateKey` or `candidatePath` matches the cleared session.
    func matches(sessionKey candidateKey: String?, transcriptPath candidatePath: String? = nil) -> Bool {
        let keyMatches = sessionKey.flatMap { cleared -> Bool? in
            guard !cleared.isEmpty, let candidate = candidateKey, !candidate.isEmpty else { return nil }
            return cleared == candidate
        } ?? false
        let pathMatches = transcriptPath.flatMap { cleared -> Bool? in
            guard !cleared.isEmpty, let candidate = candidatePath, !candidate.isEmpty else { return nil }
            return cleared == candidate
        } ?? false
        return keyMatches || pathMatches
    }

    /// Evaluates a candidate Track A read against this cleared-session barrier.
    func evaluate(
        sessionKey candidateKey: String?,
        transcriptPath candidatePath: String? = nil,
        renderedLines: [String],
        fileInode: UInt64? = nil,
        committedOffset: UInt64? = nil,
        renderedTurnStartOffsets: [UInt64] = [],
        renderedTurnStartLineIndices: [Int] = []
    ) -> FeishuClearedSessionDecision {
        guard matches(sessionKey: candidateKey, transcriptPath: candidatePath) else {
            return .liftNewSession
        }
        // Authoritative disk boundary path: when we have the pre-clear file offset and reader
        // metadata for the same append-only inode, verify post-clear user turns directly against
        // file byte offsets and structural builder line indices (immune to identical prompt/reply
        // text, unclosed Markdown code fences, trailing edits/errors, and empty pre-clear cache).
        if let baselineOffset = baselineCommittedOffset,
           fileInode != nil || committedOffset != nil || !renderedTurnStartOffsets.isEmpty {
            let inodeChanged = baselineFileInode != nil && fileInode != nil && baselineFileInode != fileInode
            let fileShrank = committedOffset != nil && (committedOffset ?? 0) < baselineOffset
            if fileShrank {
                // Append-only transcript shrank below its pre-clear committed offset (e.g. a
                // 31-turn file truncated to 0 bytes and staged back `[T1..T3]`): stay suppressed
                // without re-anchoring so earlier turns outside the 4-turn tail window never replay.
                return .suppress
            }
            if inodeChanged {
                // Atomic temp-file replacement invalidates old byte offsets: re-verify against
                // `baselineTrackALines` so atomically rewriting pre-clear turns never replays
                // history, and re-anchor `(inode, offset)` only once full pre-clear history matches.
                if let cutIndex = newTurnPrefixCutIndex(
                    in: renderedLines,
                    structuralPromptLineIndices: renderedTurnStartLineIndices
                ) {
                    return .liftSameSession(prefixCutIndex: cutIndex)
                }
                if renderedLines == baselineTrackALines,
                   let newInode = fileInode,
                   let newOffset = committedOffset {
                    return .suppressAndReanchor(inode: newInode, offset: newOffset)
                }
                return .suppress
            }
            guard let firstNewTurnIdx = renderedTurnStartOffsets.firstIndex(where: { $0 >= baselineOffset }) else {
                return .suppress
            }
            if renderedTurnStartLineIndices.count == renderedTurnStartOffsets.count,
               firstNewTurnIdx < renderedTurnStartLineIndices.count {
                return .liftSameSession(prefixCutIndex: renderedTurnStartLineIndices[firstNewTurnIdx])
            }
            let promptIndices = !renderedTurnStartLineIndices.isEmpty
                ? renderedTurnStartLineIndices
                : FeishuTerminalOutputSegmenter.topLevelUserPromptIndices(in: renderedLines)
            guard !promptIndices.isEmpty else { return .suppress }
            let newTurnCount = renderedTurnStartOffsets.count - firstNewTurnIdx
            let cutPromptIdx = max(0, promptIndices.count - newTurnCount)
            return .liftSameSession(prefixCutIndex: promptIndices[cutPromptIdx])
        }

        if let cutIndex = newTurnPrefixCutIndex(
            in: renderedLines,
            structuralPromptLineIndices: renderedTurnStartLineIndices
        ) {
            return .liftSameSession(prefixCutIndex: cutIndex)
        }
        return .suppress
    }

    /// Convenience for metadata-only checks (e.g. `capturePreviousSessionMetadata` or test-seam
    /// key-only probes without fresh lines) where we only know the key matches.
    func suppresses(sessionKey candidateKey: String?) -> Bool {
        matches(sessionKey: candidateKey, transcriptPath: nil)
    }

    /// Fallback boundary detector for non-disk/test providers or atomically replaced files.
    /// Returns the line index in `renderedLines` where a genuinely new user turn beyond
    /// `baselineTrackALines` begins, or `nil` if `renderedLines` only contains pre-clear turns.
    func newTurnPrefixCutIndex(
        in renderedLines: [String],
        structuralPromptLineIndices: [Int] = []
    ) -> Int? {
        guard !renderedLines.isEmpty, !baselineTrackALines.isEmpty, renderedLines != baselineTrackALines else {
            return nil
        }
        // Truncating pre-clear history to a shorter prefix (e.g. `[T1, T2, T3, T4]` -> `[T1, T2, T3]`)
        // never introduces a new turn.
        if baselineTrackALines.starts(with: renderedLines) {
            return nil
        }
        let newIndices = !structuralPromptLineIndices.isEmpty
            ? structuralPromptLineIndices
            : FeishuTerminalOutputSegmenter.topLevelUserPromptIndices(in: renderedLines)
        guard !newIndices.isEmpty else { return nil }

        // 1. Exact continuation: `renderedLines` starts with `baselineTrackALines` and has a new
        //    top-level user prompt strictly after the baseline.
        if renderedLines.count > baselineTrackALines.count,
           renderedLines.starts(with: baselineTrackALines) {
            return newIndices.first(where: { $0 >= baselineTrackALines.count })
        }

        let oldIndices = FeishuTerminalOutputSegmenter.topLevelUserPromptIndices(in: baselineTrackALines)
        guard !oldIndices.isEmpty else { return nil }

        // If every prompt in `renderedLines` is already a contiguous subslice of the pre-clear
        // prompt sequence (covers truncation `[T1..T4]` -> `[T1..T3]` even with trailing edit on T3),
        // there is no genuinely new post-clear turn.
        let oldPrompts = oldIndices.map { baselineTrackALines[$0] }
        let newPrompts = newIndices.map { renderedLines[$0] }
        if newPrompts.count <= oldPrompts.count {
            let maxStart = oldPrompts.count - newPrompts.count
            for start in 0...maxStart {
                if oldPrompts[start..<(start + newPrompts.count)].elementsEqual(newPrompts) {
                    return nil
                }
            }
        }

        // If all turns before the last one are unchanged in place (same turn count and identical
        // prefix up to the last turn), only the last cleared turn was edited — never a new turn.
        let editedLastTurnInPlace: Bool = {
            guard oldIndices.count == newIndices.count, let lastOld = oldIndices.last else { return false }
            if lastOld == 0 {
                return baselineTrackALines[0] == renderedLines[newIndices[0]]
            }
            return renderedLines.starts(with: baselineTrackALines[..<lastOld])
                && baselineTrackALines[lastOld] == renderedLines[newIndices[newIndices.count - 1]]
        }()
        if editedLastTurnInPlace {
            return nil
        }

        // 2. Exact rolling-window shift (`defaultMaxTurns` evicted leading turn(s), e.g.
        //    `[T1, T2, T3, T4]` -> `[T2, T3, T4, T5]`): a prompt-aligned suffix of `baselineTrackALines`
        //    matches a prefix of `renderedLines`, followed by a new user prompt.
        for oldStart in oldIndices.dropFirst() {
            let oldSuffix = baselineTrackALines[oldStart...]
            if renderedLines.count > oldSuffix.count,
               renderedLines.starts(with: oldSuffix) {
                return newIndices.first(where: { $0 >= oldSuffix.count })
            }
        }

        // 3. Prompt-sequence suffix-to-prefix alignment (handles a trailing edit/error on the last
        //    cleared turn followed by a new turn, while still suppressing trailing edits with NO new turn).
        let maxOverlap = min(oldPrompts.count, newPrompts.count)
        var overlap = 0
        if maxOverlap > 0 {
            for k in stride(from: maxOverlap, through: 1, by: -1) {
                if oldPrompts.suffix(k).elementsEqual(newPrompts.prefix(k)) {
                    overlap = k
                    break
                }
            }
        }
        if overlap == newPrompts.count {
            // Every prompt in `renderedLines` was already present at the tail of `baselineTrackALines`.
            return nil
        }
        if overlap > 0 {
            return newIndices[overlap]
        }
        // Completely disjoint prompts: all rendered turns are newer than the pre-clear window.
        return newIndices[0]
    }
}

/// Cohesive per-pane runtime state consolidating parallel pane dictionaries so
/// `unbindPane`, `finalizeExitedTopic`, and `disconnectBot` clean up atomically with zero leaks.
struct FeishuPaneState {
    /// The foreground job whose agent's setup was read (`noteAgentSetup`).
    var setupReadOfJob: Int32?
    var streamBuffer: FeishuTerminalStreamBuffer?
    var lastTrackAStream: (lines: [String], foregroundGroup: Int32)?
    var lastSessionLocation: (location: AgentSessionLocation, programName: String, pid: Int32, foregroundGroup: Int32)?
    /// Suppresses stale Track A / session-key reads of the just-cleared session after `/clear`.
    var clearedSessionSuppression: FeishuClearedSessionSuppression?
    /// Identity keys (and raw session IDs) recently cleared on this pane, used to reject late
    /// session-tagged `Stop` hooks from an aborted pre-clear session even after a new turn begins
    /// streaming.
    var recentlyClearedSessionKeys: Set<String> = []
    /// Sealed card payloads (paired with their original target binding/root) for unsynced desktop
    /// turn segments whose pre-turn flush failed when a Feishu prompt arrived first; drained as
    /// independent cards on the next sync and discarded immediately on `/clear`, `/resume`, or a
    /// session switch so stale cards can never cross a session boundary.
    var pendingUnsyncedDesktopCards: [(cardData: Data, targetBinding: FeishuTopicBinding)] = []
    /// Cooldown timestamps bounding desktop-interaction-triggered FD probes so continuous typing or
    /// scrolling in the same session does not bypass the 12s FD cache TTL on every tick.
    var lastDesktopFDProbeAt: Date?
    var lastDesktopProbeInteractionAt: Date?
    var turnAcknowledgement: (messageID: String, reactionID: String)?
    var turnAcknowledgementGeneration: Int?
    var hookTurnEndedAt: Date?
    var queuedSyncForce: Bool?
    var lastSyncedSnapshot: FeishuSyncedPaneRevision?
    var lastPatchTime: Date?
    /// Set while card sends for this pane fail; unforced syncs wait for its `retryAt`.
    var sendFailure: FeishuCardSendFailure?
    var lastTurnOutputAt: Date?
    /// Armed on `/clear` (or desktop session clear) until genuine substantive post-clear output
    /// renders (`didTurnTextChange && !segments.isEmpty`), blocking late `Stop` hooks from an
    /// aborted pre-clear turn even after a new prompt is submitted or `intrinsicState == .working`.
    var awaitingPostClearTurnOutput: Bool = false
    /// True once genuine substantive turn output (`didTurnTextChange && !segments.isEmpty`) has
    /// been observed since the most recent `/clear` or new-turn submission — never flipped solely
    /// by stale `intrinsicState == .working`.
    var hasObservedPostClearContentOutput: Bool = false
    var lastObservedTurnText: String?
    var observedOSCWorking: Bool?
    var scheduledIdleSettleGeneration: UInt64?
    var scheduledPostCompletionRecheckGeneration: UInt64?
    var scheduledRateLimitRetryGeneration: UInt64?
    var isAwaitingResumeSelection: Bool = false
    var resumeSettleUntil: Date?
    /// Timestamp when this pane revived a prior Feishu topic after restart/resume.
    var revivedAt: Date?
    /// True when a revived topic bound before Track A loaded its transcript; the first Track A
    /// snapshot must be absorbed as baseline instead of wiping `baselineLines` and replaying old turns.
    var awaitingRevivedTrackABaseline: Bool = false
    /// Set by `resolveStreamLines` on the exact tick where a revived pane first receives Track A lines.
    var pendingRevivedTrackATransition: Bool = false
    /// True when a revived topic bound while the resumed agent was idle and had not loaded Track A yet;
    /// suppresses late idle historical TUI repaints until a genuine post-revive turn begins.
    var awaitingRevivedInitialContent: Bool = false
    var activeAgentSessionKey: String?
    var lastSessionKeyProbeAt: Date?
    /// Wall-clock timestamp when the current `activeAgentSessionKey` was last observed active,
    /// used to distinguish a freshly written 1-turn desktop `/clear` session from an older
    /// 1-turn resumed session when no intermediate empty-transcript tick ran.
    var lastSessionObservedAt: Date?
    /// Latest token/context/quota snapshot extracted from the agent's transcript for card footers.
    var latestUsage: AgentUsageSnapshot?
    /// Elapsed wall-clock seconds for the most recently finished turn on this pane.
    var lastCompletedTurnElapsedSeconds: TimeInterval?
    /// Timestamp of the last Feishu Session Cleared card emitted for this pane (Feishu or local CLI),
    /// used to deduplicate multi-signal clear detection.
    var lastSessionClearedAt: Date?
    /// Suppresses local clear detection briefly after FeishuBridge itself delivered a clear command.
    var suppressLocalClearDetectionUntil: Date?
    /// True once genuine user input or turn output has occurred since `lastSessionClearedAt`.
    var hasObservedActivitySinceLastClear: Bool = true
    /// True while `finalizeLocalSessionClear` is actively finalizing a clear transition for this pane
    /// (including waiting on the pane lock or sealing an active card), preventing Signal 1/2 races.
    var localClearInFlight: Bool = false
    /// Authoritative post-clear session ID delivered by a `SessionStart` hook while another local
    /// clear finalizer was already in flight, so the in-flight clear adopts it without emitting a duplicate card.
    var pendingClearHookNewSessionID: String?
    /// Last non-generic human-readable session title observed while this session was active,
    /// preserved so post-clear hook cards still display the previous session name.
    var lastKnownSessionTitle: String?
    /// True after a same-conversation `fugue feishu send` sealed and retired the active streaming
    /// card mid-turn, until a post-send reply card is posted or the turn finishes. Prevents an
    /// immediate zero-output Stop hook from posting an empty `(Waiting for agent terminal output…)` card.
    var didSplitAfterProactiveSendInCurrentTurn: Bool = false
    /// Tail card ID that already completed a non-blocked turn on this pane, used to distinguish
    /// autonomous post-completion wakeups (e.g. Claude `<task-notification>`) from in-turn updates
    /// even when no completion `@mention` target is configured.
    var lastCompletedTailCardID: String?
}

/// Short PID-keyed cache around `AgentRegistry.locateSession` for the Feishu bridge probe path,
/// backed by `FugueFoundation.LockedTTLCache` to avoid uncached per-tick `proc_pidfdinfo` scans.
final class FeishuSessionLocationProbeCache: @unchecked Sendable {
    private struct Key: Hashable, Sendable {
        let programName: String
        let pid: Int32
        let foregroundGroup: Int32
    }

    private struct CachedLocation: Sendable {
        let location: AgentSessionLocation?
    }

    private let cache: LockedTTLCache<Key, CachedLocation>
    private let locator: @Sendable (String, Int32, Int32) -> AgentSessionLocation?
    private let fileExists: @Sendable (String) -> Bool

    init(
        ttl: TimeInterval = 1.5,
        capacity: Int = 64,
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        locator: @escaping @Sendable (String, Int32, Int32) -> AgentSessionLocation? = {
            AgentRegistry.locateSession(programName: $0, pid: $1, foregroundGroup: $2)
        },
        fileExists: @escaping @Sendable (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) {
        self.cache = LockedTTLCache(capacity: capacity, defaultTTL: ttl, now: now)
        self.locator = locator
        self.fileExists = fileExists
    }

    func locate(
        programName: String,
        pid: Int32,
        foregroundGroup: Int32,
        allowCached: Bool
    ) -> AgentSessionLocation? {
        let key = Key(programName: programName, pid: pid, foregroundGroup: foregroundGroup)
        if allowCached, let hit = cache.value(for: key) {
            if let location = hit.location {
                if fileExists(location.url.path) {
                    return location
                }
            } else {
                return nil
            }
        }
        let located = locator(programName, pid, foregroundGroup)
        cache.set(CachedLocation(location: located), for: key)
        return located
    }

    func clear() {
        cache.invalidateAll()
    }
}

/// Owns Feishu pane <-> topic bindings, per-pane sync state, archived/restored-pane session-key
/// reconciliation, exited message-ID tracking, exit-cache coordination, and off-main debounced
/// persistence with generation guards.
@MainActor
final class FeishuTopicStore {
    struct UncheckedDefaultsBox: @unchecked Sendable {
        let defaults: UserDefaults
    }

    struct PersistenceState {
        var lastBindingsGeneration: UInt64 = 0
        var lastPersistedBindingsData: Data?
        var lastArchivedGeneration: UInt64 = 0
        var lastModelCatalogGeneration: UInt64 = 0
    }

    nonisolated static let persistenceQueue = DispatchQueue(label: "com.fugue.feishu-bridge.persistence", qos: .utility)
    nonisolated static let pendingAsyncPersistCount = OSAllocatedUnfairLock(initialState: 0)
    nonisolated static let maxExitCacheBytes = FeishuExitCacheStore.maxExitCacheBytes

    nonisolated static let bindingsDefaultsKey = "feishuBridgeTopicBindings"
    nonisolated static let archivedBindingsBySessionDefaultsKey = "feishuBridgeArchivedTopicBindingsBySessionKey"
    nonisolated static let archivedBindingsByPaneDefaultsKey = "feishuBridgeArchivedTopicBindingsByPaneID"
    nonisolated static let exitedRootsDefaultsKey = "feishuBridgeExitedRootMessageIDs"
    nonisolated static let groupBindingsDefaultsKey = "feishuBridgeGroupBindings"
    nonisolated static let groupPrimaryBotDefaultsKey = "feishuBridgeGroupPrimaryBot"
    nonisolated static let paneRoutesDefaultsKey = "feishuBridgePaneRoutes"
    nonisolated static let recentRouteChatsDefaultsKey = "feishuBridgeRecentRouteChats"
    static let exitCacheScopeIDDefaultsKey = "feishuBridgeExitCacheScopeID"

    nonisolated static func enqueueAsyncPersistence(_ work: @escaping @Sendable () -> Void) {
        pendingAsyncPersistCount.withLock { $0 += 1 }
        persistenceQueue.async {
            defer { pendingAsyncPersistCount.withLock { $0 = max(0, $0 - 1) } }
            work()
        }
    }

    nonisolated static func waitForPendingAsyncPersistence() {
        if pendingAsyncPersistCount.withLock({ $0 > 0 }) {
            persistenceQueue.sync {}
        }
    }

    let defaults: UserDefaults
    let exitCacheStore: FeishuExitCacheStore
    let persistenceState = OSAllocatedUnfairLock(initialState: PersistenceState())

    let maxExitedRootMessageIDs = 128
    let maxArchivedBindings = 64

    private(set) var boundTopics: [UUID: FeishuTopicBinding] = [:] {
        didSet {
            onBoundTopicsChanged?(boundTopics)
        }
    }
    /// Flat-layout group bindings keyed by group chat ID.
    private(set) var groupBindings: [String: FeishuGroupBinding] = [:] {
        didSet {
            onGroupBindingsChanged?(groupBindings)
        }
    }
    /// Per-group `/primary` choices keyed by chat ID: true makes this bot the group's primary bot,
    /// false makes it wait for an @mention. Groups without an entry wait for one too.
    private(set) var groupPrimaryBotOverrides: [String: Bool] = [:]
    /// Per-pane topic destinations set from CLI, Settings, or inherited from a session default, keyed by pane ID.
    private(set) var paneRoutes: [UUID: FeishuPaneRoute] = [:] {
        didSet {
            onPaneRoutesChanged?(paneRoutes)
        }
    }
    /// Recently chosen group chat IDs for topic routing, used to sort groups in the Settings picker.
    private(set) var recentRouteChatDates: [String: Date] = [:]
    var paneStates: [UUID: FeishuPaneState] = [:]
    /// Panes an operation is working on; take and release them with `lockPane` and `unlockPane`.
    private(set) var inFlightPanes: Set<UUID> = []
    /// What holds each pane in `inFlightPanes` and since when, for the warning about a long wait.
    private(set) var paneLockHolders: [UUID: (holder: String, since: Date)] = [:]
    /// How long a message from Feishu waits for its pane before Fugue says it was not delivered.
    var inboundPaneLockTimeout: TimeInterval = 30
    var nextTurnAcknowledgementGeneration: Int = 0
    private(set) var exitedRootMessageIDs: [String] = []
    /// Resumable topic bindings archived on agent exit or Fugue shutdown, keyed by `agentSessionKey`
    /// (`<agent>:<sessionID>`) and by previous `paneID` (fallback for restored panes before probe).
    private(set) var archivedBindingsBySessionKey: [String: FeishuTopicBinding] = [:]
    private(set) var archivedBindingsByPaneID: [UUID: FeishuTopicBinding] = [:]

    var onBoundTopicsChanged: (([UUID: FeishuTopicBinding]) -> Void)?
    var onGroupBindingsChanged: (([String: FeishuGroupBinding]) -> Void)?
    var onPaneRoutesChanged: (([UUID: FeishuPaneRoute]) -> Void)?

    private var persistBindingsWorkItem: DispatchWorkItem?
    private var bindingsPersistGeneration: UInt64 = 0
    private var archivedPersistGeneration: UInt64 = 0

    var hasPendingBindingsPersist: Bool {
        persistBindingsWorkItem != nil
    }

    var exitCacheFlushInterval: TimeInterval {
        get { exitCacheStore.flushInterval }
        set { exitCacheStore.flushInterval = newValue }
    }

    var exitCacheDirectoryURL: URL {
        exitCacheStore.directory
    }

    var trackedTrackAStreamPaneCount: Int {
        paneStates.values.filter { $0.lastTrackAStream != nil }.count
    }

    var trackedTurnAcknowledgementCount: Int {
        paneStates.values.filter { $0.turnAcknowledgement != nil }.count
    }

    var trackedTurnAcknowledgementGenerationCount: Int {
        paneStates.values.filter { $0.turnAcknowledgementGeneration != nil }.count
    }

    var trackedHookTurnEndedPaneCount: Int {
        paneStates.values.filter { $0.hookTurnEndedAt != nil }.count
    }

    init(
        defaults: UserDefaults = .app,
        exitCacheDirectory: URL? = nil
    ) {
        self.defaults = defaults
        let resolvedExitCache = Self.resolveExitCacheDirectory(defaults: defaults, override: exitCacheDirectory)
        self.exitCacheStore = FeishuExitCacheStore(
            directory: resolvedExitCache.directory,
            usesTempIsolation: resolvedExitCache.isTempIsolated
        )

        Self.waitForPendingAsyncPersistence()

        if let data = defaults.data(forKey: Self.bindingsDefaultsKey) {
            do {
                let decoded = try JSONDecoder().decode([UUID: FeishuTopicBinding].self, from: data)
                self.boundTopics = decoded
                if !decoded.isEmpty {
                    let boundIDs = Array(decoded.keys)
                    let store = self.exitCacheStore
                    Task(priority: .utility) {
                        await store.preload(paneIDs: boundIDs)
                    }
                }
            } catch {
                FeishuBridgeLogger.lifecycle.warning("Failed to decode persisted Feishu topic bindings: \(error.localizedDescription, privacy: .public)")
            }
        }
        if let data = defaults.data(forKey: Self.groupBindingsDefaultsKey) {
            do {
                self.groupBindings = try JSONDecoder().decode([String: FeishuGroupBinding].self, from: data)
            } catch {
                FeishuBridgeLogger.lifecycle.warning("Failed to decode persisted Feishu group bindings: \(error.localizedDescription, privacy: .public)")
            }
        }
        if let data = defaults.data(forKey: Self.groupPrimaryBotDefaultsKey),
           let overrides = try? JSONDecoder().decode([String: Bool].self, from: data) {
            self.groupPrimaryBotOverrides = overrides
        }
        if let data = defaults.data(forKey: Self.paneRoutesDefaultsKey) {
            do {
                self.paneRoutes = try JSONDecoder().decode([UUID: FeishuPaneRoute].self, from: data)
            } catch {
                FeishuBridgeLogger.lifecycle.warning("Failed to decode persisted Feishu pane routes: \(error.localizedDescription, privacy: .public)")
            }
        }
        if let data = defaults.data(forKey: Self.recentRouteChatsDefaultsKey),
           let decoded = try? JSONDecoder().decode([String: Date].self, from: data) {
            self.recentRouteChatDates = decoded
        }
        if let savedExitedRoots = defaults.stringArray(forKey: Self.exitedRootsDefaultsKey) {
            self.exitedRootMessageIDs = savedExitedRoots
        }
        if let data = defaults.data(forKey: Self.archivedBindingsBySessionDefaultsKey) {
            do {
                self.archivedBindingsBySessionKey = try JSONDecoder().decode([String: FeishuTopicBinding].self, from: data)
            } catch {
                FeishuBridgeLogger.lifecycle.warning("Failed to decode persisted archived bindings by session: \(error.localizedDescription, privacy: .public)")
            }
        }
        if let data = defaults.data(forKey: Self.archivedBindingsByPaneDefaultsKey) {
            do {
                self.archivedBindingsByPaneID = try JSONDecoder().decode([UUID: FeishuTopicBinding].self, from: data)
            } catch {
                FeishuBridgeLogger.lifecycle.warning("Failed to decode persisted archived bindings by pane: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    deinit {
        persistBindingsWorkItem?.cancel()
        persistBindingsWorkItem = nil
    }

    // MARK: - Active Topic Bindings

    func binding(for paneID: UUID) -> FeishuTopicBinding? {
        boundTopics[paneID]
    }

    func setBinding(_ binding: FeishuTopicBinding, for paneID: UUID) {
        boundTopics[paneID] = binding
    }

    @discardableResult
    func removeBinding(for paneID: UUID) -> FeishuTopicBinding? {
        boundTopics.removeValue(forKey: paneID)
    }

    func findBinding(forMessage msg: FeishuInboundMessage) -> FeishuTopicBinding? {
        let candidateIDs = [msg.rootID, msg.parentID, msg.messageID].compactMap { $0 }
        guard !candidateIDs.isEmpty else { return nil }
        return boundTopics.values.first { binding in
            candidateIDs.contains { binding.matchesMessageID($0) }
        }
    }

    // MARK: - Flat Group Bindings

    func groupBinding(forChat chatID: String) -> FeishuGroupBinding? {
        groupBindings[chatID.trimmingCharacters(in: .whitespacesAndNewlines)]
    }

    func groupBinding(forPane paneID: UUID) -> FeishuGroupBinding? {
        groupBindings.values.first { $0.paneID == paneID }
    }

    /// Binds `chatID` to `paneID`, replacing the group's previous pane and the pane's previous group.
    /// Returns the bindings it replaced so callers can stop streaming into those groups.
    @discardableResult
    func setGroupBinding(chatID: String, chatName: String, paneID: UUID, now: Date = Date()) -> [FeishuGroupBinding] {
        let cleanChatID = chatID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanChatID.isEmpty else { return [] }
        let displaced = groupBindings.values.filter { binding in
            (binding.chatID == cleanChatID && binding.paneID != paneID)
                || (binding.paneID == paneID && binding.chatID != cleanChatID)
        }
        for binding in displaced {
            groupBindings.removeValue(forKey: binding.chatID)
        }
        let name = chatName.trimmingCharacters(in: .whitespacesAndNewlines)
        let existing = groupBindings[cleanChatID].flatMap { $0.paneID == paneID ? $0 : nil }
        var binding = FeishuGroupBinding(
            chatID: cleanChatID,
            chatName: name.isEmpty ? (groupBindings[cleanChatID]?.chatName ?? cleanChatID) : name,
            paneID: paneID,
            boundAt: existing?.boundAt ?? now
        )
        // Rebinding the same tab keeps its renaming history; a new tab starts over.
        binding.observedSessionName = existing?.observedSessionName
        binding.expectedChatName = existing?.expectedChatName
        binding.autoRenameStopped = existing?.autoRenameStopped
        groupBindings[cleanChatID] = binding
        persistGroupBindings()
        return displaced
    }

    /// Applies `mutate` to the group's binding, if it still exists.
    func updateGroupBinding(chatID: String, _ mutate: (inout FeishuGroupBinding) -> Void) {
        let cleanChatID = chatID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var binding = groupBindings[cleanChatID] else { return }
        mutate(&binding)
        guard binding != groupBindings[cleanChatID] else { return }
        groupBindings[cleanChatID] = binding
        persistGroupBindings()
    }

    func primaryBotOverride(forChat chatID: String) -> Bool? {
        groupPrimaryBotOverrides[chatID.trimmingCharacters(in: .whitespacesAndNewlines)]
    }

    /// Records a group's `/primary` choice; nil returns the group to the global policy.
    func setPrimaryBotOverride(_ value: Bool?, forChat chatID: String) {
        let cleanChatID = chatID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanChatID.isEmpty else { return }
        groupPrimaryBotOverrides[cleanChatID] = value
        if groupPrimaryBotOverrides.isEmpty {
            defaults.removeObject(forKey: Self.groupPrimaryBotDefaultsKey)
        } else if let data = try? JSONEncoder().encode(groupPrimaryBotOverrides) {
            defaults.set(data, forKey: Self.groupPrimaryBotDefaultsKey)
        }
    }

    @discardableResult
    func removeGroupBinding(chatID: String) -> FeishuGroupBinding? {
        let removed = groupBindings.removeValue(forKey: chatID.trimmingCharacters(in: .whitespacesAndNewlines))
        if removed != nil { persistGroupBindings() }
        return removed
    }

    /// Moves a group binding from a pane of the previous app run to the pane restored in its place.
    func migrateGroupBinding(fromPaneID oldPaneID: UUID, toPaneID newPaneID: UUID) {
        guard oldPaneID != newPaneID,
              var binding = groupBinding(forPane: oldPaneID),
              groupBinding(forPane: newPaneID) == nil else { return }
        binding.paneID = newPaneID
        groupBindings[binding.chatID] = binding
        persistGroupBindings()
    }

    private func persistGroupBindings() {
        if groupBindings.isEmpty {
            defaults.removeObject(forKey: Self.groupBindingsDefaultsKey)
        } else if let data = try? JSONEncoder().encode(groupBindings) {
            defaults.set(data, forKey: Self.groupBindingsDefaultsKey)
        }
    }

    // MARK: - Pane Routes

    func paneRoute(forPane paneID: UUID) -> FeishuPaneRoute? {
        paneRoutes[paneID]
    }

    /// Records that `paneID`'s topics open in `chatID` from now on, replacing any earlier route.
    @discardableResult
    func setPaneRoute(
        chatID: String,
        chatName: String,
        chatMode: String?,
        paneID: UUID,
        now: Date = Date()
    ) -> FeishuPaneRoute {
        let cleanChatID = chatID.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanName = chatName.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanMode = chatMode?.trimmingCharacters(in: .whitespacesAndNewlines)
        let route = FeishuPaneRoute(
            chatID: cleanChatID,
            chatName: cleanName.isEmpty ? cleanChatID : cleanName,
            chatMode: (cleanMode?.isEmpty ?? true) ? nil : cleanMode,
            paneID: paneID,
            routedAt: now
        )
        paneRoutes[paneID] = route
        recordRecentRouteChat(cleanChatID, at: now)
        persistPaneRoutes()
        return route
    }

    func recentRouteDate(forChatID chatID: String) -> Date? {
        recentRouteChatDates[chatID.trimmingCharacters(in: .whitespacesAndNewlines)]
    }

    func recordRecentRouteChat(_ chatID: String, at date: Date = Date()) {
        let cleanChatID = chatID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanChatID.isEmpty else { return }
        if let existing = recentRouteChatDates[cleanChatID], existing >= date { return }
        recentRouteChatDates[cleanChatID] = date
        if recentRouteChatDates.count > 50 {
            let kept = recentRouteChatDates.sorted { $0.value > $1.value }.prefix(50)
            recentRouteChatDates = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        }
        if let data = try? JSONEncoder().encode(recentRouteChatDates) {
            defaults.set(data, forKey: Self.recentRouteChatsDefaultsKey)
        }
    }

    @discardableResult
    func removePaneRoute(forPane paneID: UUID) -> FeishuPaneRoute? {
        let removed = paneRoutes.removeValue(forKey: paneID)
        if removed != nil { persistPaneRoutes() }
        return removed
    }

    /// Moves a route from a pane of the previous app run to the pane restored in its place.
    func migratePaneRoute(fromPaneID oldPaneID: UUID, toPaneID newPaneID: UUID) {
        guard oldPaneID != newPaneID,
              var route = paneRoutes[oldPaneID],
              paneRoutes[newPaneID] == nil else { return }
        paneRoutes.removeValue(forKey: oldPaneID)
        route.paneID = newPaneID
        paneRoutes[newPaneID] = route
        persistPaneRoutes()
    }

    /// Drops the routes of panes that are no longer open and returns them.
    @discardableResult
    func prunePaneRoutes(keeping livePaneIDs: Set<UUID>) -> [FeishuPaneRoute] {
        let stale = paneRoutes.values.filter { !livePaneIDs.contains($0.paneID) }
        guard !stale.isEmpty else { return [] }
        for route in stale {
            paneRoutes.removeValue(forKey: route.paneID)
        }
        persistPaneRoutes()
        return stale
    }

    private func persistPaneRoutes() {
        if paneRoutes.isEmpty {
            defaults.removeObject(forKey: Self.paneRoutesDefaultsKey)
        } else if let data = try? JSONEncoder().encode(paneRoutes) {
            defaults.set(data, forKey: Self.paneRoutesDefaultsKey)
        }
    }

    func findBinding(forCardAction action: FeishuInboundCardAction) -> FeishuTopicBinding? {
        if !action.openMessageID.isEmpty,
           let match = boundTopics.values.first(where: { $0.matchesMessageID(action.openMessageID) }) {
            return match
        }
        if let blockRaw = action.value["block"], !blockRaw.isEmpty {
            let cleaned = blockRaw.hasPrefix("block:") ? String(blockRaw.dropFirst(6)) : blockRaw
            if let uuid = UUID(uuidString: cleaned) {
                return boundTopics[uuid]
            }
        }
        return nil
    }

    // MARK: - Per-Pane Locking & State Cleanup

    /// How long a wait for a pane runs before it is logged as a warning.
    static let slowPaneLockWarningAfter: TimeInterval = 10

    /// Waits until no other operation works on the pane, then takes it for `holder`. Returns false,
    /// without the pane, when `timeout` runs out or the task is cancelled. A wait past
    /// `slowPaneLockWarningAfter` is logged with what holds the pane, since nothing else shows it.
    @discardableResult
    func waitForPaneIdleAndLock(_ paneID: UUID, holder: String = #function, timeout: TimeInterval? = nil) async -> Bool {
        let started = Date()
        var warned = false
        while inFlightPanes.contains(paneID) {
            // A cancelled task's sleep returns at once, so without this the loop would spin.
            if Task.isCancelled { return false }
            let waited = Date().timeIntervalSince(started)
            if let timeout, waited >= timeout {
                FeishuBridgeLogger.sync.warning("\(holder, privacy: .public) gave up after \(waited, format: .fixed(precision: 1))s waiting for pane \(paneID.uuidString, privacy: .public): \(self.describePaneLockHolder(paneID), privacy: .public)")
                return false
            }
            if !warned, waited >= Self.slowPaneLockWarningAfter {
                warned = true
                FeishuBridgeLogger.sync.warning("\(holder, privacy: .public) has waited \(waited, format: .fixed(precision: 1))s for pane \(paneID.uuidString, privacy: .public): \(self.describePaneLockHolder(paneID), privacy: .public)")
            }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        lockPane(paneID, holder: holder)
        return true
    }

    /// Optional observer invoked whenever any lock holder releases a pane via `unlockPane`,
    /// allowing `FeishuBridgeSyncEngine` to drain `queuedSyncForce` uniformly across all lock sites.
    var onPaneUnlocked: ((UUID) -> Void)?

    /// Takes a pane that `inFlightPanes` shows free.
    func lockPane(_ paneID: UUID, holder: String = #function) {
        inFlightPanes.insert(paneID)
        paneLockHolders[paneID] = (holder, Date())
    }

    func unlockPane(_ paneID: UUID) {
        inFlightPanes.remove(paneID)
        paneLockHolders[paneID] = nil
        onPaneUnlocked?(paneID)
    }

    func describePaneLockHolder(_ paneID: UUID) -> String {
        guard let held = paneLockHolders[paneID] else { return "held, holder unknown" }
        return "held by \(held.holder) for \(String(format: "%.1f", Date().timeIntervalSince(held.since)))s"
    }

    func recordTrackedTranscriptLocation(
        _ location: AgentSessionLocation,
        paneID: UUID,
        programName: String,
        pid: Int32,
        foregroundGroup: Int32
    ) {
        let previousPath = paneStates[paneID]?.lastSessionLocation?.location.url.path
        paneStates[paneID, default: FeishuPaneState()].lastSessionLocation = (location, programName, pid, foregroundGroup)
        if let previousPath,
           previousPath != location.url.path,
           !paneStates.values.contains(where: { $0.lastSessionLocation?.location.url.path == previousPath }) {
            AgentTranscriptTailReader.shared.evict(path: previousPath)
        }
    }

    func clearTrackedTranscriptLocation(for paneID: UUID) {
        guard let previousPath = paneStates[paneID]?.lastSessionLocation?.location.url.path else { return }
        paneStates[paneID]?.lastSessionLocation = nil
        if !paneStates.values.contains(where: { $0.lastSessionLocation?.location.url.path == previousPath }) {
            AgentTranscriptTailReader.shared.evict(path: previousPath)
        }
    }

    /// Atomically removes all per-pane runtime state, evicts unshared Track A transcript caches,
    /// invokes `onRemoveReaction` for any pending typing acknowledgement, and returns any removed buffer.
    @discardableResult
    func clearPaneState(
        for paneID: UUID,
        onRemoveReaction: ((String, String) -> Void)? = nil
    ) -> FeishuTerminalStreamBuffer? {
        guard let removed = paneStates.removeValue(forKey: paneID) else { return nil }
        if let tracked = removed.lastSessionLocation {
            let path = tracked.location.url.path
            if !paneStates.values.contains(where: { $0.lastSessionLocation?.location.url.path == path }) {
                AgentTranscriptTailReader.shared.evict(path: path)
            }
        }
        if let acknowledgement = removed.turnAcknowledgement {
            onRemoveReaction?(acknowledgement.messageID, acknowledgement.reactionID)
        }
        return removed.streamBuffer
    }

    func clearAllPaneStates() {
        let removedStates = paneStates
        paneStates.removeAll()
        for state in removedStates.values {
            if let tracked = state.lastSessionLocation {
                AgentTranscriptTailReader.shared.evict(path: tracked.location.url.path)
            }
        }
    }

    func clearQueuedAndIdleTimersForStop() {
        for paneID in Array(paneStates.keys) {
            paneStates[paneID]?.queuedSyncForce = nil
            paneStates[paneID]?.scheduledIdleSettleGeneration = nil
            paneStates[paneID]?.scheduledPostCompletionRecheckGeneration = nil
            paneStates[paneID]?.scheduledRateLimitRetryGeneration = nil
        }
    }

    // MARK: - Exited Root Tracking

    func isExitedRootMessageID(_ id: String) -> Bool {
        exitedRootMessageIDs.contains(id)
    }

    func recordExitedRootMessageIDs(_ ids: [String]) {
        var changed = false
        for id in ids where !id.isEmpty {
            if !exitedRootMessageIDs.contains(id) {
                exitedRootMessageIDs.append(id)
                changed = true
            }
        }
        if exitedRootMessageIDs.count > maxExitedRootMessageIDs {
            exitedRootMessageIDs.removeFirst(exitedRootMessageIDs.count - maxExitedRootMessageIDs)
            changed = true
        }
        if changed {
            defaults.set(exitedRootMessageIDs, forKey: Self.exitedRootsDefaultsKey)
        }
    }

    func clearExitedRootMessageIDs(_ ids: [String]) {
        let targets = Set(ids.filter { !$0.isEmpty })
        guard !targets.isEmpty else { return }
        let before = exitedRootMessageIDs.count
        exitedRootMessageIDs.removeAll { targets.contains($0) }
        if exitedRootMessageIDs.count != before {
            defaults.set(exitedRootMessageIDs, forKey: Self.exitedRootsDefaultsKey)
        }
    }

    // MARK: - Archived Bindings & Restored-Pane / Session-Key Reconciliation

    func archiveBindingForResume(
        _ binding: FeishuTopicBinding,
        livePane: TerminalPane?,
        sessionIdentityProvider: ((TerminalPane) -> String?)? = nil,
        explicitSessionKey: String? = nil,
        persist: Bool = true
    ) {
        guard !binding.rootMessageID.isEmpty else { return }
        var resolvedKey = explicitSessionKey
            ?? binding.agentSessionKey
            ?? paneStates[binding.paneID]?.activeAgentSessionKey
            ?? paneStates[binding.paneID]?.lastSessionLocation?.location.identityKey
            ?? archivedBindingsByPaneID[binding.paneID]?.agentSessionKey
        if resolvedKey == nil, let pane = livePane {
            if let customKey = sessionIdentityProvider?(pane), !customKey.isEmpty {
                resolvedKey = customKey
            } else if pane.controlMetrics.pid > 0 {
                let program = pane.programName.isEmpty ? pane.title : pane.programName
                resolvedKey = AgentRegistry.locateSession(
                    programName: program,
                    pid: pane.controlMetrics.pid,
                    foregroundGroup: pane.foregroundGroup
                )?.identityKey
            }
        }
        var archived = binding
        archived.agentSessionKey = resolvedKey
        // Never overwrite a lost agent name with a shell fallback (e.g. `zsh`) when a canonical agent
        // can still be recovered from the session key or a previous archive for the same pane.
        if CodingAgent.detect(text: archived.agentName) == nil {
            if let key = resolvedKey,
               let prefix = key.split(separator: ":", maxSplits: 1).first,
               let recovered = CodingAgent(rawValue: String(prefix)) {
                archived.agentName = recovered.label
            } else if let priorName = archivedBindingsByPaneID[binding.paneID]?.agentName,
                      CodingAgent.detect(text: priorName) != nil {
                archived.agentName = priorName
            }
        }
        archived.activityState = .idle
        archived.pendingTurnPrompt = nil
        archived.previousTurnPromptBaseline = nil
        archived.pendingTurnSentAt = nil
        archived.pendingCompletionNotifyOpenID = nil
        archived.pendingCompletionIsLocalTurn = nil
        archived.pendingTurnStartedAt = nil
        archived.hasObservedTurnWorkingOrOutput = nil
        archived.turnLaunchCommand = nil
        archived.hasObservedForegroundAgent = nil
        archived.launchedFromShellAt = nil
        archived.lastUpdatedAt = Date()

        archivedBindingsByPaneID[binding.paneID] = archived
        if let key = resolvedKey, !key.isEmpty {
            archivedBindingsBySessionKey[key] = archived
        }
        if persist {
            persistArchivedBindings()
        }
    }

    func archiveAllActiveBindingsForShutdown(
        paneLocator: (UUID) -> TerminalPane?,
        sessionIdentityProvider: ((TerminalPane) -> String?)?
    ) {
        guard !boundTopics.isEmpty else { return }
        for (paneID, binding) in boundTopics {
            archiveBindingForResume(
                binding,
                livePane: paneLocator(paneID),
                sessionIdentityProvider: sessionIdentityProvider,
                persist: false
            )
        }
        persistArchivedBindings(immediate: true)
    }

    func pruneArchivedBindings(matchingRootID: String?, paneID: UUID?, sessionKey: String?) {
        var changed = false
        if let paneID, archivedBindingsByPaneID.removeValue(forKey: paneID) != nil {
            changed = true
        }
        if let sessionKey, !sessionKey.isEmpty, archivedBindingsBySessionKey.removeValue(forKey: sessionKey) != nil {
            changed = true
        }
        if let rootID = matchingRootID, !rootID.isEmpty {
            let beforePane = archivedBindingsByPaneID.count
            archivedBindingsByPaneID = archivedBindingsByPaneID.filter { $0.value.rootMessageID != rootID }
            let beforeSession = archivedBindingsBySessionKey.count
            archivedBindingsBySessionKey = archivedBindingsBySessionKey.filter { $0.value.rootMessageID != rootID }
            if archivedBindingsByPaneID.count != beforePane || archivedBindingsBySessionKey.count != beforeSession {
                changed = true
            }
        }
        if changed {
            persistArchivedBindings()
        }
    }

    /// Looks up a previously bound Feishu topic for `pane` (from archived exits/shutdowns or a
    /// crash-orphaned `boundTopics` entry) so resuming an agent conversation or relaunching Fugue
    /// continues inside the exact prior Feishu topic instead of creating a duplicate one.
    func takeResumableBinding(
        for pane: TerminalPane,
        probedSessionKey: String?,
        isPaneLive: (UUID) -> Bool,
        onClearStalePane: (UUID) -> Void
    ) -> FeishuTopicBinding? {
        func rootInUseByOtherLivePane(_ rootID: String, ignoringPaneID: UUID? = nil) -> Bool {
            guard !rootID.isEmpty else { return true }
            return boundTopics.values.contains { binding in
                guard binding.rootMessageID == rootID,
                      binding.paneID != pane.id,
                      binding.paneID != ignoringPaneID else { return false }
                return isPaneLive(binding.paneID)
            }
        }

        func clearStaleBindingsSharingRoot(_ rootID: String, keepingPaneID: UUID) {
            guard !rootID.isEmpty else { return }
            let staleIDs = boundTopics.values
                .filter { $0.rootMessageID == rootID && $0.paneID != keepingPaneID && !isPaneLive($0.paneID) }
                .map(\.paneID)
            for staleID in staleIDs {
                boundTopics.removeValue(forKey: staleID)
                onClearStalePane(staleID)
            }
        }

        // 1. Exact live conversation key (`claude:<id>`, `agy:<id>`, `codex:<id>`, etc.)
        if let key = probedSessionKey, !key.isEmpty {
            if let archived = archivedBindingsBySessionKey[key],
               !rootInUseByOtherLivePane(archived.rootMessageID) {
                clearStaleBindingsSharingRoot(archived.rootMessageID, keepingPaneID: pane.id)
                pruneArchivedBindings(matchingRootID: archived.rootMessageID, paneID: archived.paneID, sessionKey: key)
                return archived
            }
            if let stale = boundTopics.values.first(where: {
                $0.paneID != pane.id && $0.agentSessionKey == key && !isPaneLive($0.paneID)
            }), !rootInUseByOtherLivePane(stale.rootMessageID, ignoringPaneID: stale.paneID) {
                clearStaleBindingsSharingRoot(stale.rootMessageID, keepingPaneID: pane.id)
                pruneArchivedBindings(matchingRootID: stale.rootMessageID, paneID: stale.paneID, sessionKey: key)
                return stale
            }
        }

        // 2. SessionRestore conversation key carried on the restored pane (before agent opens transcript FD)
        if let restoredKey = pane.restoredAgentSessionKey,
           !restoredKey.isEmpty,
           (probedSessionKey == nil || probedSessionKey == restoredKey) {
            if let archived = archivedBindingsBySessionKey[restoredKey],
               !rootInUseByOtherLivePane(archived.rootMessageID) {
                clearStaleBindingsSharingRoot(archived.rootMessageID, keepingPaneID: pane.id)
                pruneArchivedBindings(matchingRootID: archived.rootMessageID, paneID: archived.paneID, sessionKey: restoredKey)
                return archived
            }
            if let stale = boundTopics.values.first(where: {
                $0.paneID != pane.id && $0.agentSessionKey == restoredKey && !isPaneLive($0.paneID)
            }), !rootInUseByOtherLivePane(stale.rootMessageID, ignoringPaneID: stale.paneID) {
                clearStaleBindingsSharingRoot(stale.rootMessageID, keepingPaneID: pane.id)
                pruneArchivedBindings(matchingRootID: stale.rootMessageID, paneID: stale.paneID, sessionKey: restoredKey)
                return stale
            }
        }

        // 3. SessionRestore previous pane UUID fallback (for agents without a probeable sessionID)
        if let prevID = pane.restoredFromPaneID {
            let compatible: (FeishuTopicBinding) -> Bool = { candidate in
                guard let probed = probedSessionKey, !probed.isEmpty,
                      let saved = candidate.agentSessionKey, !saved.isEmpty else {
                    return true
                }
                return probed == saved
            }
            if let archived = archivedBindingsByPaneID[prevID],
               compatible(archived),
               !rootInUseByOtherLivePane(archived.rootMessageID) {
                clearStaleBindingsSharingRoot(archived.rootMessageID, keepingPaneID: pane.id)
                pruneArchivedBindings(matchingRootID: archived.rootMessageID, paneID: prevID, sessionKey: archived.agentSessionKey)
                return archived
            }
            if let stale = boundTopics[prevID],
               !isPaneLive(prevID),
               compatible(stale),
               !rootInUseByOtherLivePane(stale.rootMessageID, ignoringPaneID: prevID) {
                clearStaleBindingsSharingRoot(stale.rootMessageID, keepingPaneID: pane.id)
                pruneArchivedBindings(matchingRootID: stale.rootMessageID, paneID: prevID, sessionKey: stale.agentSessionKey)
                return stale
            }
        }

        return nil
    }

    // MARK: - Exit Cache & Tail Payload Metadata

    static func resolveExitCacheDirectory(
        defaults: UserDefaults,
        override: URL?
    ) -> (directory: URL, isTempIsolated: Bool) {
        if let override {
            return (override, false)
        }
        let isRunningTests = NSClassFromString("XCTestCase") != nil
        if !isRunningTests {
            let launchStateDir = try? FugueStateDirectory.launchRawPath(
                arguments: CommandLine.arguments,
                environment: ProcessInfo.processInfo.environment,
                infoDictionary: Bundle.main.infoDictionary
            )
            if let rawStateDir = launchStateDir,
               let resolvedStateDir = try? FugueStateDirectory.resolve(rawPath: rawStateDir, create: false) {
                return (resolvedStateDir.appendingPathComponent("feishu-exit-cache", isDirectory: true), false)
            }
            if defaults === UserDefaults.standard {
                let dir = FugueStateDirectory.effectiveHomeDirectoryURL()
                    .appendingPathComponent("Library/Application Support/Fugue/feishu-exit-cache", isDirectory: true)
                return (dir, false)
            }
        }
        let scopeID: String
        if let existing = defaults.string(forKey: exitCacheScopeIDDefaultsKey), !existing.isEmpty {
            scopeID = existing
        } else {
            scopeID = UUID().uuidString.lowercased()
            defaults.set(scopeID, forKey: exitCacheScopeIDDefaultsKey)
        }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-feishu-exit-cache-\(scopeID)", isDirectory: true)
        return (tempDir, true)
    }

    func exitCacheFileURL(for paneID: UUID) -> URL {
        exitCacheStore.fileURL(for: paneID)
    }

    nonisolated static func cappedExitCacheText(_ text: String, maxBytes: Int = maxExitCacheBytes) -> String {
        FeishuExitCacheStore.cappedText(text, maxBytes: maxBytes)
    }

    func recordExitCacheText(_ text: String, for paneID: UUID) {
        exitCacheStore.record(text, for: paneID)
    }

    func flushExitCacheSynchronously() {
        exitCacheStore.flushForShutdown()
    }

    func takeExitCacheTextAndDelete(for paneID: UUID, needRead: Bool) -> String? {
        exitCacheStore.takeAndDeleteImmediately(for: paneID, needRead: needRead)
    }

    func clearAllExitCaches() {
        exitCacheStore.clearAllImmediately()
    }

    func applyBindingTailState(
        binding: inout FeishuTopicBinding,
        paneID: UUID,
        rawSignature: String,
        segmentIndex: Int,
        pendingPrompt: String?,
        mentionOpenID: String?,
        terminalText: String
    ) {
        binding.lastSignature = rawSignature.hasPrefix(FeishuTerminalStreamBuffer.sha256Prefix)
            ? rawSignature
            : FeishuTerminalStreamBuffer.compactPayloadHash(for: rawSignature)
        binding.lastSegmentIndex = max(1, segmentIndex)
        binding.lastPendingPrompt = pendingPrompt
        binding.lastMentionOpenID = mentionOpenID
        recordExitCacheText(terminalText, for: paneID)
    }

    func recoverPersistedTail(
        for binding: FeishuTopicBinding,
        prefetchedExitText: String?,
        alreadyCheckedExitCache: Bool
    ) async -> (segmentIndex: Int, pendingPrompt: String?, mentionOpenID: String?, terminalText: String)? {
        let sidecarText: String?
        if let prefetchedExitText {
            sidecarText = prefetchedExitText
        } else if alreadyCheckedExitCache {
            sidecarText = nil
        } else {
            sidecarText = await exitCacheStore.read(for: binding.paneID)
        }
        let isModernHash = binding.lastSignature.hasPrefix(FeishuTerminalStreamBuffer.sha256Prefix)
        let hasCompactMetadata = binding.lastSegmentIndex != nil
            || binding.lastPendingPrompt != nil
            || binding.lastMentionOpenID != nil
        if let sidecarText, !sidecarText.isEmpty {
            return (
                max(1, binding.lastSegmentIndex ?? 1),
                binding.lastPendingPrompt,
                binding.lastMentionOpenID,
                sidecarText
            )
        }
        if isModernHash || hasCompactMetadata {
            return (
                max(1, binding.lastSegmentIndex ?? 1),
                binding.lastPendingPrompt,
                binding.lastMentionOpenID,
                sidecarText ?? ""
            )
        }
        return Self.parseSegmentPayloadSignature(binding.lastSignature)
    }

    static func bufferHasRecoverableRawTail(_ buffer: FeishuTerminalStreamBuffer?) -> Bool {
        guard let buffer,
              let tailCardID = buffer.segmentCardIDs.last,
              let payload = buffer.lastSentPayloadByCardID[tailCardID] else {
            return false
        }
        return parseSegmentPayloadSignature(payload) != nil
    }

    static func segmentPayloadSignature(
        agentName: String,
        tabTitle: String,
        displayPath: String,
        activityState: FeishuAgentActivityState,
        terminalText: String,
        segmentIndex: Int,
        isSealed: Bool,
        pendingPrompt: String?,
        blockID: String,
        allowInboundControl: Bool,
        mentionOpenID: String? = nil,
        footer: String? = nil,
        cursorQuestionSignature: String? = nil
    ) -> String {
        var metaParts: [String] = [mentionOpenID ?? ""]
        if let footer, !footer.isEmpty {
            metaParts.append(footer)
        } else if let cursorQuestionSignature, !cursorQuestionSignature.isEmpty {
            metaParts.append("")
        }
        if let cursorQuestionSignature, !cursorQuestionSignature.isEmpty {
            metaParts.append("cq:\(cursorQuestionSignature)")
        }
        let mentionSlot = metaParts.joined(separator: "\u{1E}")
        return "\(agentName)\u{1F}\(tabTitle)\u{1F}\(displayPath)\u{1F}\(activityState.rawValue)\u{1F}\(segmentIndex)\u{1F}\(isSealed ? 1 : 0)\u{1F}\(pendingPrompt ?? "")\u{1F}\(mentionSlot)\u{1F}\(terminalText)"
    }

    static func parseSegmentPayloadSignature(
        _ signature: String
    ) -> (segmentIndex: Int, pendingPrompt: String?, mentionOpenID: String?, terminalText: String)? {
        guard !signature.isEmpty,
              !signature.hasPrefix(FeishuTerminalStreamBuffer.sha256Prefix) else { return nil }
        let parts = signature.split(separator: "\u{1F}", maxSplits: 8, omittingEmptySubsequences: false)
        if parts.count == 9 {
            let segIdx = Int(parts[4]) ?? 1
            let pending = parts[6].isEmpty ? nil : String(parts[6])
            let rawMentionSlot = String(parts[7])
            let mentionToken = rawMentionSlot.split(separator: "\u{1E}", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            let mention = mentionToken.isEmpty ? nil : mentionToken
            return (max(1, segIdx), pending, mention, String(parts[8]))
        }
        if parts.count == 8 {
            let segIdx = Int(parts[4]) ?? 1
            let pending = parts[6].isEmpty ? nil : String(parts[6])
            return (max(1, segIdx), pending, nil, String(parts[7]))
        }
        return nil
    }

    // MARK: - Off-Main Debounced Persistence (with Generation Guards)

    func persistBindings(immediate: Bool = true) {
        if immediate {
            persistBindingsWorkItem?.cancel()
            persistBindingsWorkItem = nil
            writePersistedBindingsIfChanged(asyncOffMainActor: false)
            return
        }
        guard persistBindingsWorkItem == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.persistBindingsWorkItem = nil
            self.writePersistedBindingsIfChanged(asyncOffMainActor: true)
        }
        persistBindingsWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    func writePersistedBindingsIfChanged(asyncOffMainActor: Bool = false) {
        bindingsPersistGeneration &+= 1
        let generation = bindingsPersistGeneration
        let snapshot = boundTopics
        let defaultsBox = UncheckedDefaultsBox(defaults: defaults)
        let stateLock = persistenceState
        let defaultsKey = Self.bindingsDefaultsKey

        let persistBlock: @Sendable () -> Void = {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data: Data
            do {
                data = try encoder.encode(snapshot)
            } catch {
                FeishuBridgeLogger.lifecycle.warning("Failed to encode topic bindings for persistence: \(error.localizedDescription, privacy: .public)")
                return
            }
            let shouldWrite = stateLock.withLock { state -> Bool in
                guard generation >= state.lastBindingsGeneration else { return false }
                state.lastBindingsGeneration = generation
                if state.lastPersistedBindingsData == data {
                    return false
                }
                state.lastPersistedBindingsData = data
                return true
            }
            if shouldWrite {
                defaultsBox.defaults.set(data, forKey: defaultsKey)
            }
        }

        if asyncOffMainActor {
            Self.enqueueAsyncPersistence(persistBlock)
        } else {
            Self.persistenceQueue.sync(execute: persistBlock)
        }
    }

    func persistArchivedBindings(immediate: Bool = false) {
        if archivedBindingsBySessionKey.count > maxArchivedBindings {
            let keep = Set(
                archivedBindingsBySessionKey
                    .sorted { $0.value.lastUpdatedAt > $1.value.lastUpdatedAt }
                    .prefix(maxArchivedBindings)
                    .map(\.key)
            )
            archivedBindingsBySessionKey = archivedBindingsBySessionKey.filter { keep.contains($0.key) }
        }
        if archivedBindingsByPaneID.count > maxArchivedBindings {
            let keep = Set(
                archivedBindingsByPaneID
                    .sorted { $0.value.lastUpdatedAt > $1.value.lastUpdatedAt }
                    .prefix(maxArchivedBindings)
                    .map(\.key)
            )
            archivedBindingsByPaneID = archivedBindingsByPaneID.filter { keep.contains($0.key) }
        }
        archivedPersistGeneration &+= 1
        let generation = archivedPersistGeneration
        let bySessionSnapshot = archivedBindingsBySessionKey
        let byPaneSnapshot = archivedBindingsByPaneID
        let defaultsBox = UncheckedDefaultsBox(defaults: defaults)
        let stateLock = persistenceState
        let work: @Sendable () -> Void = {
            if stateLock.withLock({ generation < $0.lastArchivedGeneration }) {
                return
            }
            let encoder = JSONEncoder()
            let sessionData: Data?
            do {
                sessionData = try encoder.encode(bySessionSnapshot)
            } catch {
                FeishuBridgeLogger.lifecycle.warning("Failed to encode archived bindings by session: \(error.localizedDescription, privacy: .public)")
                sessionData = nil
            }
            let paneData: Data?
            do {
                paneData = try encoder.encode(byPaneSnapshot)
            } catch {
                FeishuBridgeLogger.lifecycle.warning("Failed to encode archived bindings by pane: \(error.localizedDescription, privacy: .public)")
                paneData = nil
            }
            let shouldCommit = stateLock.withLock { state -> Bool in
                guard generation >= state.lastArchivedGeneration else { return false }
                state.lastArchivedGeneration = generation
                return true
            }
            guard shouldCommit else { return }
            if let sessionData {
                defaultsBox.defaults.set(sessionData, forKey: FeishuTopicStore.archivedBindingsBySessionDefaultsKey)
            }
            if let paneData {
                defaultsBox.defaults.set(paneData, forKey: FeishuTopicStore.archivedBindingsByPaneDefaultsKey)
            }
        }
        if immediate {
            Self.persistenceQueue.sync(execute: work)
        } else {
            Self.enqueueAsyncPersistence(work)
        }
    }

    func flushForStop() {
        if persistBindingsWorkItem != nil {
            persistBindings(immediate: true)
        }
        Self.persistenceQueue.sync {}
        flushExitCacheSynchronously()
        clearQueuedAndIdleTimersForStop()
    }

    func resetForDisconnect(advancingModelCatalogGeneration modelCatalogGen: UInt64) {
        boundTopics.removeAll()
        clearAllPaneStates()
        inFlightPanes.removeAll()
        paneLockHolders.removeAll()
        clearAllExitCaches()
        exitedRootMessageIDs.removeAll()
        archivedBindingsBySessionKey.removeAll()
        archivedBindingsByPaneID.removeAll()
        archivedPersistGeneration &+= 1
        let archivedGen = archivedPersistGeneration
        persistenceState.withLock { state in
            state.lastArchivedGeneration = max(state.lastArchivedGeneration, archivedGen)
            state.lastModelCatalogGeneration = max(state.lastModelCatalogGeneration, modelCatalogGen)
        }
        persistBindings(immediate: true)
        defaults.removeObject(forKey: Self.exitedRootsDefaultsKey)
        defaults.removeObject(forKey: Self.archivedBindingsBySessionDefaultsKey)
        defaults.removeObject(forKey: Self.archivedBindingsByPaneDefaultsKey)
        groupBindings.removeAll()
        defaults.removeObject(forKey: Self.groupBindingsDefaultsKey)
        groupPrimaryBotOverrides.removeAll()
        defaults.removeObject(forKey: Self.groupPrimaryBotDefaultsKey)
    }
}
