import CTerminal
import Foundation
import FugueCodingAgents
import FugueControlProtocol
import os

/// Owns coding-agent detection, PTY output observation, tick scheduling with idle backoff,
/// dual-track capture + off-main classification, topic card synchronization, exit finalization,
/// and agent Stop-hook / typing-reaction lifecycles.
@MainActor
final class FeishuBridgeSyncEngine {
    struct Environment {
        let preferences: () -> FeishuBridgePreferences
        let updatePreferences: ((inout FeishuBridgePreferences) -> Void) -> Void
        let models: () -> [WorkspaceModel]
        let botDisplayName: () -> String?
        let botOpenID: () -> String?
        let boundChatMode: () -> String?
        let hasGroupAllMessageScope: () -> Bool?
        let discoveredChats: () -> [FeishuDiscoveredChat]
        var isSilentScheduledPane: (UUID) -> Bool = { _ in false }
        /// fugue-server streams this pane's terminal to Feishu itself (its own topic, a run it
        /// scheduled): the app never opens a second topic for it.
        var isServerOwnedPane: (UUID) -> Bool = { _ in false }
        var isAwaitingLaunchConfirmation: (UUID) -> Bool = { _ in false }
        /// fugue-server streams every topic itself (`feishu_sync.v1`): this engine then runs no
        /// tick, auto-binding, output- or hook-triggered syncs at all.
        var serverStreamsTopics: () -> Bool = { false }
        var onLocalPaneInput: (TerminalPane, Data, TerminalInputOrigin) -> Void = { _, _, _ in }
        var onAgentSessionStartHook: (UUID, String, String?, String?) -> Void = { _, _, _, _ in }
        var onCodexPendingUserInput: (TerminalPane, FeishuTopicBinding, AgentPendingUserInput?, String, String) -> Void = { _, _, _, _, _ in }
        var hasActiveAsk: (UUID) -> Bool = { _ in false }
        var onPaneStateCleared: (UUID) -> Void = { _ in }
    }

    static let turnInProgressReaction = "Typing"
    static let baseTickInterval: TimeInterval = 3.0
    static let idleDiscoveryBackoffIntervals: [TimeInterval] = [3.0, 6.0, 15.0, 30.0]
    static let idleBoundBackoffIntervals: [TimeInterval] = [3.0, 6.0, 15.0]
    static let defaultOutputSyncDebounce: TimeInterval = 0.25
    static let maxNewRepliesPerTick = 2
    static let defaultTailCaptureRows = 1200
    nonisolated static let defaultPendingTurnBridgeWindow: TimeInterval = 12.0
    static let shellLaunchGraceWindow: TimeInterval = 8.0

    static let agentGlyphIDs: Set<String> = CodingAgent.allIconGlyphIDs.union([
        "trae", "traex", "gemini", "amp", "copilot", "crush", "devin",
        "droid", "goose", "grok", "hermes", "junie", "kiro",
        "maki", "openclaw", "prime-agent"
    ])

    static let interactiveShellNames: Set<String> = [
        "zsh", "bash", "sh", "fish", "nushell", "nu", "tcsh", "csh", "ksh", "dash"
    ]

    static let singleTokenAgentNames: Set<String> = CodingAgent.allSingleTokenNames.union([
        "gemini", "aider", "goose", "amp", "crush", "kiro", "junie"
    ])

    let topicStore: FeishuTopicStore
    let authPolicy: FeishuBridgeAuthPolicy
    let webTerminalHost: FeishuWebTerminalHost
    let messaging: FeishuBridgeMessaging
    private let env: Environment
    /// The other bots in each group, for mention-free messages and the hints on group cards.
    lazy var groupBotRoster = FeishuGroupBotRoster(
        messaging: messaging,
        preferences: env.preferences,
        botOpenID: env.botOpenID,
        botDisplayName: env.botDisplayName
    )
    /// Groups with an auto-rename request in flight, and when a failed one may try again.
    var groupRenamesInFlight: Set<String> = []
    var groupRenameRetryAfter: [String: Date] = [:]
    /// A new session name per group and when it first showed up; it renames the group once it holds.
    var groupNamePendingSince: [String: (name: String, since: Date)] = [:]
    /// Session-clear placeholder names requested to bypass the 10s stability wait per flat group.
    var immediateGroupRenameNames: [String: String] = [:]
    /// Failed attempts at the current name per group; the name is given up after a few.
    var groupRenameFailures: [String: (name: String, count: Int)] = [:]

    /// Optional test seams for injecting deterministic terminal frames and transcript data.
    var terminalCaptureProvider: ((TerminalPane) -> String)?
    var viewportSnapshotProvider: ((TerminalPane) -> TerminalViewportCursorSnapshot?)?
    var transcriptExtractorProvider: ((TerminalPane) -> (transcript: FeishuTrackATranscript, modifiedAt: Date)?)?
    var sessionIdentityProvider: ((TerminalPane) -> String?)?
    /// Test hook: Track A virtual-screen lines for a pane (production reads the agent's own transcript).
    var trackAStreamLinesProvider: ((TerminalPane) -> [String]?)?
    /// Test hook: inject a deterministic local statusLine snapshot for Claude Code / Antigravity panes.
    var statuslineSnapshotProvider: ((TerminalPane) -> AgentStatuslineSnapshot?)?
    /// Test hook: redirect local statusLine snapshot reads/cleanup to a temporary directory.
    var statuslineDirectoryOverride: URL?

    /// Quiet window required after the last terminal delta before a non-OSC agent is considered finished.
    var idleCompletionSettleInterval: TimeInterval = 3.5
    var pendingTurnBridgeWindow: TimeInterval = FeishuBridgeSyncEngine.defaultPendingTurnBridgeWindow
    var minPatchInterval: TimeInterval = 1.5
    /// Short non-forced recheck after Stop-hook / OSC-done completion to catch late Track A JSONL flushes.
    var postCompletionRecheckDelay: TimeInterval = 0.45

    var sessionLocationProbeCache = FeishuSessionLocationProbeCache()
    let cardFooterCache = FeishuCardFooterExtensionCache()
    let statuslineCache = AgentStatuslineCache()

    private(set) var tickTimer: Timer?
    private(set) var currentTickInterval: TimeInterval = FeishuBridgeSyncEngine.baseTickInterval
    private var consecutiveIdleDiscoveryTicks: Int = 0
    private var paneOutputObservers: [UUID: (pane: TerminalPane, token: UUID)] = [:]
    private var paneInputObservers: [UUID: (pane: TerminalPane, token: UUID)] = [:]
    private var dirtyOutputPaneIDs: Set<UUID> = []
    private var debouncedOutputSyncTask: Task<Void, Never>?
    private var debouncedOutputSyncFireUptime: TimeInterval = 0
    private var isTickLoopRunning = false
    private var hasObservedWorkspaceModel = false
    private var lastTickHadActiveAgent = true

    init(
        topicStore: FeishuTopicStore,
        authPolicy: FeishuBridgeAuthPolicy,
        webTerminalHost: FeishuWebTerminalHost,
        messaging: FeishuBridgeMessaging,
        environment: Environment
    ) {
        self.topicStore = topicStore
        self.authPolicy = authPolicy
        self.webTerminalHost = webTerminalHost
        self.messaging = messaging
        self.env = environment
        topicStore.onPaneUnlocked = { [weak self] paneID in
            guard let self, self.topicStore.paneStates[paneID]?.queuedSyncForce != nil else { return }
            self.scheduleQueuedSyncDrain(for: paneID)
        }
    }

    deinit {
        tickTimer?.invalidate()
        tickTimer = nil
        debouncedOutputSyncTask?.cancel()
        debouncedOutputSyncTask = nil
        debouncedOutputSyncFireUptime = 0
        let observersToDetach = paneOutputObservers
        let inputObserversToDetach = paneInputObservers
        if !observersToDetach.isEmpty || !inputObserversToDetach.isEmpty {
            Task { @MainActor in
                for entry in observersToDetach.values {
                    entry.pane.removeOutputActivityObserver(entry.token)
                }
                for entry in inputObserversToDetach.values {
                    entry.pane.removeInputObserver(entry.token)
                }
            }
        }
    }

    // MARK: - Lifecycle & Output Observers

    func stop() {
        suspendTickTimer()
        debouncedOutputSyncTask?.cancel()
        debouncedOutputSyncTask = nil
        debouncedOutputSyncFireUptime = 0
        removeAllPaneOutputObservers()
    }

    func resetForDisconnect() {
        removeAllPaneOutputObservers()
        dirtyOutputPaneIDs.removeAll()
        debouncedOutputSyncTask?.cancel()
        debouncedOutputSyncTask = nil
        debouncedOutputSyncFireUptime = 0
        sessionLocationProbeCache.clear()
        cardFooterCache.reset()
        statuslineCache.clear()
        groupBotRoster.reset()
        groupRenameRetryAfter.removeAll()
        groupNamePendingSince.removeAll()
        immediateGroupRenameNames.removeAll()
        groupRenameFailures.removeAll()
    }

    func locatePane(_ paneID: UUID) -> (WorkspaceModel, TerminalPane)? {
        for model in env.models() where !model.isClosed {
            if let pane = model.panes[paneID], !pane.isClosed {
                return (model, pane)
            }
        }
        return nil
    }

    func registerOutputObserverIfNeeded(for pane: TerminalPane) {
        let paneID = pane.id
        if let existingOut = paneOutputObservers[paneID], existingOut.pane === pane,
           let existingIn = paneInputObservers[paneID], existingIn.pane === pane {
            return
        }
        removePaneOutputObserver(for: paneID)
        let token = pane.addOutputActivityObserver { [weak self] in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.notifyBoundPaneOutputArrived(paneID: paneID)
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.notifyBoundPaneOutputArrived(paneID: paneID)
                }
            }
        }
        let inputToken = pane.addInputObserver { [weak self, weak pane] data, origin in
            guard let self, let pane else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self.env.onLocalPaneInput(pane, data, origin)
                }
            } else {
                Task { @MainActor [weak self, weak pane] in
                    guard let self, let pane else { return }
                    self.env.onLocalPaneInput(pane, data, origin)
                }
            }
        }
        paneOutputObservers[paneID] = (pane: pane, token: token)
        paneInputObservers[paneID] = (pane: pane, token: inputToken)
    }

    func removePaneOutputObserver(for paneID: UUID) {
        if let entry = paneOutputObservers.removeValue(forKey: paneID) {
            entry.pane.removeOutputActivityObserver(entry.token)
        }
        if let entry = paneInputObservers.removeValue(forKey: paneID) {
            entry.pane.removeInputObserver(entry.token)
        }
    }

    func removeAllPaneOutputObservers() {
        let existing = paneOutputObservers
        paneOutputObservers.removeAll()
        for entry in existing.values {
            entry.pane.removeOutputActivityObserver(entry.token)
        }
        let existingInputs = paneInputObservers
        paneInputObservers.removeAll()
        for entry in existingInputs.values {
            entry.pane.removeInputObserver(entry.token)
        }
    }

    /// Computes how long to wait before capturing & classifying PTY output for `paneID`.
    /// Responds in 250ms on state transitions, idle→working wakeups, or pending turns,
    /// while pacing steady-state streaming bursts to `minPatchInterval` so we don't run
    /// 5 wasted captures & regex classification passes before Feishu's patch cooldown elapses.
    func outputSyncDebounceDelay(for paneID: UUID, now: Date = Date()) -> TimeInterval {
        guard terminalCaptureProvider == nil,
              let binding = topicStore.binding(for: paneID),
              binding.activityState == .working,
              binding.pendingTurnPrompt == nil,
              binding.pendingTurnSentAt == nil,
              let state = topicStore.paneStates[paneID],
              state.hookTurnEndedAt == nil,
              state.queuedSyncForce == nil,
              let lastPatch = state.lastPatchTime else {
            return Self.defaultOutputSyncDebounce
        }
        if let (_, pane) = locatePane(paneID) {
            let oscState = Self.resolveActivityStatus(from: pane)
            if oscState != .idle && oscState != binding.activityState {
                return Self.defaultOutputSyncDebounce
            }
        }
        let remaining = minPatchInterval - now.timeIntervalSince(lastPatch)
        guard remaining > Self.defaultOutputSyncDebounce else {
            return Self.defaultOutputSyncDebounce
        }
        return min(remaining, minPatchInterval)
    }

    /// Event-driven trigger invoked when a bound/monitored PTY emits output.
    /// Coalesces rapid burst output into a single debounced sync so idle panes wake at ~0 Hz.
    func notifyBoundPaneOutputArrived(paneID: UUID) {
        guard !env.serverStreamsTopics() else { return }
        let prefs = env.preferences()
        guard prefs.enabled, prefs.isConfigured else { return }
        dirtyOutputPaneIDs.insert(paneID)
        if tickTimer == nil || currentTickInterval > Self.baseTickInterval {
            ensureTickTimer()
        }
        let desiredDelay = outputSyncDebounceDelay(for: paneID)
        let nowUptime = ProcessInfo.processInfo.systemUptime
        let desiredFireUptime = nowUptime + desiredDelay
        if debouncedOutputSyncTask != nil {
            if desiredFireUptime + 0.05 < debouncedOutputSyncFireUptime {
                debouncedOutputSyncTask?.cancel()
                debouncedOutputSyncTask = nil
                debouncedOutputSyncFireUptime = 0
            } else {
                return
            }
        }
        debouncedOutputSyncFireUptime = desiredFireUptime
        let sleepNanos = UInt64(max(0.01, desiredDelay) * 1_000_000_000)
        debouncedOutputSyncTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: sleepNanos)
            guard let self, !Task.isCancelled else { return }
            self.debouncedOutputSyncTask = nil
            self.debouncedOutputSyncFireUptime = 0
            await self.flushDirtyOutputPanes()
        }
    }

    func flushDirtyOutputPanes() async {
        guard !env.serverStreamsTopics() else {
            dirtyOutputPaneIDs.removeAll()
            return
        }
        let prefs = env.preferences()
        guard prefs.enabled, prefs.isConfigured, !isTickLoopRunning else { return }
        let pending = dirtyOutputPaneIDs
        dirtyOutputPaneIDs.removeAll()
        guard !pending.isEmpty else { return }
        isTickLoopRunning = true
        defer { isTickLoopRunning = false }
        let models = env.models().filter { !$0.isClosed }
        for model in models {
            for paneID in pending {
                guard let pane = model.panes[paneID], !pane.isClosed, topicStore.binding(for: paneID) != nil else { continue }
                if topicStore.inFlightPanes.contains(paneID) {
                    let existingForce = topicStore.paneStates[paneID]?.queuedSyncForce ?? false
                    topicStore.paneStates[paneID, default: FeishuPaneState()].queuedSyncForce = existingForce
                    continue
                }
                do {
                    if let updated = try await syncPaneInternal(
                        pane: pane,
                        in: model,
                        force: false,
                        allowCreateTopic: false
                    ) {
                        if updated.activityState == .working || updated.activityState == .blocked || updated.pendingTurnPrompt != nil || updated.pendingCompletionNotifyOpenID != nil {
                            lastTickHadActiveAgent = true
                        }
                    }
                } catch {
                    FeishuBridgeLogger.sync.warning("Output-triggered pane sync failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
        if let nextDirty = dirtyOutputPaneIDs.first {
            notifyBoundPaneOutputArrived(paneID: nextDirty)
        }
    }

    func suspendTickTimer() {
        tickTimer?.invalidate()
        tickTimer = nil
        currentTickInterval = 0
    }

    private func scheduleTickTimer(interval: TimeInterval) {
        tickTimer?.invalidate()
        currentTickInterval = interval
        // Bound panes sync immediately via PTY output observers (`notifyBoundPaneOutputArrived`).
        // This low-frequency watchdog discovers auto-bind candidates, checks exited processes,
        // and drives active-turn settle transitions, backing off or suspending when idle.
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isTickLoopRunning else { return }
                let prefs = self.env.preferences()
                if !self.lastTickHadActiveAgent && self.dirtyOutputPaneIDs.isEmpty && !self.discoversPanes(prefs) && self.topicStore.boundTopics.isEmpty {
                    self.suspendTickTimer()
                    return
                }
                self.isTickLoopRunning = true
                defer {
                    self.isTickLoopRunning = false
                    if let nextDirty = self.dirtyOutputPaneIDs.first {
                        self.notifyBoundPaneOutputArrived(paneID: nextDirty)
                    }
                }
                await self.tickStreamingLoop()
            }
        }
        timer.tolerance = min(5.0, max(1.0, interval * 0.25))
        tickTimer = timer
    }

    func ensureTickTimer() {
        let prefs = env.preferences()
        guard prefs.enabled && prefs.isConfigured, !env.serverStreamsTopics() else {
            suspendTickTimer()
            return
        }
        if topicStore.boundTopics.isEmpty && !discoversPanes(prefs) {
            suspendTickTimer()
            return
        }
        consecutiveIdleDiscoveryTicks = 0
        if tickTimer == nil || currentTickInterval != Self.baseTickInterval {
            scheduleTickTimer(interval: Self.baseTickInterval)
        }
    }

    func adjustTickTimerCadence(sawCandidateAgentPane: Bool, hasActiveActivity: Bool = true) {
        let prefs = env.preferences()
        guard prefs.enabled && prefs.isConfigured else {
            suspendTickTimer()
            return
        }
        if !topicStore.boundTopics.isEmpty {
            if hasActiveActivity {
                consecutiveIdleDiscoveryTicks = 0
                if tickTimer == nil || currentTickInterval != Self.baseTickInterval {
                    scheduleTickTimer(interval: Self.baseTickInterval)
                }
                return
            }
            // All bound topics are idle and unchanged; back off up to 15s so the app can sleep
            // while still detecting silent process exits (any PTY output immediately snaps to 3s).
            consecutiveIdleDiscoveryTicks += 1
            let idx = min(consecutiveIdleDiscoveryTicks, Self.idleBoundBackoffIntervals.count - 1)
            let nextInterval = Self.idleBoundBackoffIntervals[idx]
            if tickTimer == nil || currentTickInterval != nextInterval {
                scheduleTickTimer(interval: nextInterval)
            }
            return
        }
        if sawCandidateAgentPane && (hasActiveActivity || discoversPanes(prefs)) {
            consecutiveIdleDiscoveryTicks = 0
            if tickTimer == nil || currentTickInterval != Self.baseTickInterval {
                scheduleTickTimer(interval: Self.baseTickInterval)
            }
            return
        }
        // 0 bound topics & 0 active candidate agent panes: suspend if nothing can bind, else back off up to 30s.
        if !discoversPanes(prefs) {
            suspendTickTimer()
            return
        }
        consecutiveIdleDiscoveryTicks += 1
        let idx = min(consecutiveIdleDiscoveryTicks, Self.idleDiscoveryBackoffIntervals.count - 1)
        let nextInterval = Self.idleDiscoveryBackoffIntervals[idx]
        if tickTimer == nil || currentTickInterval != nextInterval {
            scheduleTickTimer(interval: nextInterval)
        }
    }

    // MARK: - Pane Sync Queueing, Unbind & Shutdown

    func syncPane(_ paneID: UUID, force: Bool = true) {
        guard !env.serverStreamsTopics() else { return }
        guard let (_, pane) = locatePane(paneID) else { return }
        guard paneHostsAgent(pane) else { return }
        guard mayCreateTopic(for: paneID) else { return }
        if let existingQueued = topicStore.paneStates[paneID]?.queuedSyncForce {
            topicStore.paneStates[paneID, default: FeishuPaneState()].queuedSyncForce = existingQueued || force
        } else {
            topicStore.paneStates[paneID, default: FeishuPaneState()].queuedSyncForce = force
        }
        if topicStore.inFlightPanes.contains(paneID) {
            return
        }
        scheduleQueuedSyncDrain(for: paneID)
    }

    func scheduleQueuedSyncDrain(for paneID: UUID) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard !self.topicStore.inFlightPanes.contains(paneID),
                  let nextForce = self.topicStore.paneStates[paneID]?.queuedSyncForce else {
                return
            }
            self.topicStore.paneStates[paneID]?.queuedSyncForce = nil
            guard let (model, pane) = self.locatePane(paneID),
                  self.paneHostsAgent(pane) else {
                return
            }
            let allowCreate = self.mayCreateTopic(for: paneID)
            guard allowCreate else { return }
            do {
                _ = try await self.syncPaneInternal(
                    pane: pane,
                    in: model,
                    force: nextForce,
                    allowCreateTopic: allowCreate
                )
            } catch {
                FeishuBridgeLogger.sync.warning("Queued pane sync failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func notifyPaneStateCleared(for paneID: UUID) {
        env.onPaneStateCleared(paneID)
    }

    @discardableResult
    func clearPaneState(for paneID: UUID) -> FeishuTerminalStreamBuffer? {
        removePaneOutputObserver(for: paneID)
        dirtyOutputPaneIDs.remove(paneID)
        clearStatuslineSnapshot(for: paneID, removeDirectory: true)
        env.onPaneStateCleared(paneID)
        let prefs = env.preferences()
        return topicStore.clearPaneState(for: paneID) { [messaging] messageID, reactionID in
            Task {
                _ = await messaging.removeReaction(
                    messageID: messageID,
                    reactionID: reactionID,
                    preferences: prefs
                )
            }
        }
    }

    func unbindPane(_ paneID: UUID) {
        let removedBinding = topicStore.removeBinding(for: paneID)
        let activeSessionKey = removedBinding?.agentSessionKey ?? topicStore.paneStates[paneID]?.activeAgentSessionKey
        let removedBuffer = clearPaneState(for: paneID)
        topicStore.pruneArchivedBindings(
            matchingRootID: removedBinding?.rootMessageID,
            paneID: paneID,
            sessionKey: activeSessionKey
        )
        let prefetchedExitText = topicStore.takeExitCacheTextAndDelete(
            for: paneID,
            needRead: removedBinding != nil && !FeishuTopicStore.bufferHasRecoverableRawTail(removedBuffer)
        )
        webTerminalHost.revoke(paneID: paneID)
        authPolicy.pruneGrants(
            forClosedPaneIDs: [paneID],
            preferences: env.preferences(),
            updatePreferences: env.updatePreferences
        )
        topicStore.persistBindings(immediate: true)
        if let removedBinding {
            topicStore.recordExitedRootMessageIDs(removedBinding.allRootMessageIDs)
            let livePane = locatePane(paneID)?.1
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.patchExitedCards(
                    for: removedBinding,
                    buffer: removedBuffer,
                    livePane: livePane,
                    prefetchedExitText: prefetchedExitText
                )
            }
        }
    }

    func tickStreamingLoop() async {
        let prefs = env.preferences()
        guard prefs.enabled, prefs.isConfigured, !env.serverStreamsTopics() else {
            suspendTickTimer()
            return
        }
        let models = env.models().filter { !$0.isClosed }
        if !models.isEmpty {
            hasObservedWorkspaceModel = true
        }
        var sawActiveAgent = false
        var sawCandidateAgentPane = false
        var sawUnboundAutoBindCandidate = false
        var sawAnySyncWork = false
        let dirtyThisPass = dirtyOutputPaneIDs
        dirtyOutputPaneIDs.removeAll()
        await reconcileGroupBindings(models: models)
        reconcilePaneRoutes(models: models)

        for model in models {
            for tab in model.tabs {
                for paneID in tab.paneIDs {
                    guard let pane = model.panes[paneID] else { continue }
                    let isCandidate = !pane.isClosed && pane.exited == nil && Self.isAgentCandidatePane(pane)
                    if isCandidate {
                        sawCandidateAgentPane = true
                    }
                    if let existing = topicStore.binding(for: pane.id) {
                        if Self.hasAgentProcessExited(
                            pane: pane,
                            binding: existing,
                            isAwaitingLaunchConfirmation: env.isAwaitingLaunchConfirmation(pane.id)
                        ) {
                            sawAnySyncWork = true
                            await finalizeExitedTopic(paneID: pane.id, livePane: pane, reason: "the agent exited or the tab closed")
                            continue
                        }
                        registerOutputObserverIfNeeded(for: pane)
                        let hasPendingActivity = existing.activityState == .working
                            || existing.activityState == .blocked
                            || existing.pendingTurnPrompt != nil
                            || existing.pendingCompletionNotifyOpenID != nil
                            || !(topicStore.paneStates[pane.id]?.pendingUnsyncedDesktopCards.isEmpty ?? true)
                            || dirtyThisPass.contains(pane.id)
                            || hasRecentDesktopInteractionNeedingProbe(for: pane, now: Date())
                        if !hasPendingActivity && topicStore.paneStates[pane.id]?.queuedSyncForce == nil {
                            if let snap = topicStore.paneStates[pane.id]?.lastSyncedSnapshot,
                               snap.generation == pane.terminalGeneration,
                               snap.title == pane.title,
                               snap.programName == pane.programName,
                               snap.foregroundGroup == pane.foregroundGroup,
                               !Self.hasTrackAFileChanged(since: snap, paneState: topicStore.paneStates[pane.id]) {
                                continue
                            }
                        }
                    } else {
                        guard isCandidate, mayCreateTopic(for: pane.id) else {
                            continue
                        }
                        sawUnboundAutoBindCandidate = true
                    }
                    sawAnySyncWork = true
                    if topicStore.inFlightPanes.contains(pane.id) {
                        let existingForce = topicStore.paneStates[pane.id]?.queuedSyncForce ?? false
                        topicStore.paneStates[pane.id, default: FeishuPaneState()].queuedSyncForce = existingForce
                        continue
                    }
                    do {
                        let allowCreate = mayCreateTopic(for: pane.id)
                        if let updated = try await syncPaneInternal(
                            pane: pane,
                            in: model,
                            force: false,
                            allowCreateTopic: allowCreate
                        ) {
                            if topicStore.binding(for: pane.id) != nil {
                                registerOutputObserverIfNeeded(for: pane)
                            }
                            if updated.activityState == .working || updated.activityState == .blocked || updated.pendingTurnPrompt != nil || updated.pendingCompletionNotifyOpenID != nil {
                                sawActiveAgent = true
                            }
                        }
                    } catch {
                        FeishuBridgeLogger.sync.warning("Tick pane sync failed: \(error.localizedDescription, privacy: .public)")
                    }
                }
            }
        }
        lastTickHadActiveAgent = sawActiveAgent

        // Finalize and prune bindings for panes that were closed or came from a previous app session
        let currentModels = env.models().filter { !$0.isClosed }
        if !currentModels.isEmpty {
            hasObservedWorkspaceModel = true
        }
        if !currentModels.isEmpty || hasObservedWorkspaceModel {
            var currentLivePaneIDs = Set<UUID>()
            var pendingRestorePaneIDs = Set<UUID>()
            var pendingRestoreSessionKeys = Set<String>()
            for model in currentModels {
                for tab in model.tabs {
                    for paneID in tab.paneIDs {
                        if let pane = model.panes[paneID], !pane.isClosed, pane.exited == nil {
                            currentLivePaneIDs.insert(pane.id)
                            let isRestoredPane = pane.restoredFromPaneID != nil || pane.restoredAgentSessionKey != nil
                            let isRestoringAgent = pane.hasPendingFirstPromptInput
                                || !Self.interactiveShellNames.contains(ProgramIconCatalog.normalized(pane.programName))
                                // An agent wrapper still waiting to start the resumed agent is a shell
                                // script (`claude-vps` runs as `bash`), not the shell back at its prompt.
                                || (isRestoredPane && pane.controlMetrics.pid > 0 && !pane.isForegroundInteractiveShell())
                            if isRestoringAgent {
                                if let prevID = pane.restoredFromPaneID {
                                    pendingRestorePaneIDs.insert(prevID)
                                }
                                if let key = pane.restoredAgentSessionKey, !key.isEmpty {
                                    pendingRestoreSessionKeys.insert(key)
                                }
                            }
                        }
                    }
                }
            }
            let staleIDs = Array(topicStore.boundTopics.keys).filter { id in
                guard !currentLivePaneIDs.contains(id), !topicStore.inFlightPanes.contains(id) else { return false }
                if pendingRestorePaneIDs.contains(id) { return false }
                if let key = topicStore.binding(for: id)?.agentSessionKey, pendingRestoreSessionKeys.contains(key) {
                    return false
                }
                return true
            }
            for id in staleIDs {
                await finalizeExitedTopic(paneID: id, livePane: nil, reason: "its pane is gone and no restored tab claims it")
            }
        }
        adjustTickTimerCadence(
            sawCandidateAgentPane: sawCandidateAgentPane,
            hasActiveActivity: sawActiveAgent || sawUnboundAutoBindCandidate || !dirtyOutputPaneIDs.isEmpty || sawAnySyncWork
        )
    }

    func archiveActiveBindingsForShutdown() {
        topicStore.archiveAllActiveBindingsForShutdown(
            paneLocator: { self.locatePane($0)?.1 },
            sessionIdentityProvider: sessionIdentityProvider
        )
    }

    /// Ends every bound topic as Fugue quits. A pane in `resumedPaneIDs` gets its agent conversation
    /// back on the next launch, so when its turn has finished its cards keep their state instead of
    /// turning to "Exited"; a turn still running is cut off by the quit and is marked exited.
    func finalizeAllBoundTopicsForShutdown(resumedPaneIDs: Set<UUID> = []) async {
        if topicStore.hasPendingBindingsPersist {
            topicStore.persistBindings(immediate: true)
        }
        let prefs = env.preferences()
        guard prefs.enabled, prefs.isConfigured, !topicStore.boundTopics.isEmpty else { return }
        // The quit waits on this only briefly, so a pane another operation holds is not waited for.
        let lockDeadline = Date().addingTimeInterval(Self.shutdownPaneLockBudget)
        let ids = Array(topicStore.boundTopics.keys)
        for id in ids {
            let livePane = locatePane(id)?.1
            let keepsCards = resumedPaneIDs.contains(id)
                && topicStore.binding(for: id).map(Self.hasSettledTurn) == true
            let finalized = await finalizeExitedTopic(
                paneID: id,
                livePane: livePane,
                patchCards: !keepsCards,
                lockTimeout: max(0, lockDeadline.timeIntervalSinceNow),
                reason: "Fugue is quitting"
            )
            if !finalized {
                dropBindingsLeftForResume(resumedPaneIDs.intersection([id]))
            }
        }
    }

    /// How long quitting waits in all for panes that other operations hold; under the quit's deadline.
    static let shutdownPaneLockBudget: TimeInterval = 0.8

    /// Removes, unfinished, the bindings of panes the next launch resumes that quitting has not ended
    /// (a pane stayed busy, or the quit's deadline came first). They were archived as the quit began,
    /// so the restored tab takes them back. Left active, the next launch could find one without its
    /// tab and mark its cards exited although the conversation continues.
    func dropBindingsLeftForResume(_ paneIDs: Set<UUID>) {
        let left = paneIDs.filter { topicStore.binding(for: $0) != nil }
        guard !left.isEmpty else { return }
        for id in left {
            _ = topicStore.removeBinding(for: id)
            FeishuBridgeLogger.sync.notice("Left the topic of pane \(id.uuidString, privacy: .public) for the next launch to resume; quitting could not end it")
        }
        topicStore.persistBindings(immediate: true)
    }

    /// Nothing is running, waiting for an answer, or still to be announced.
    static func hasSettledTurn(_ binding: FeishuTopicBinding) -> Bool {
        binding.activityState != .working
            && binding.activityState != .blocked
            && binding.pendingTurnPrompt == nil
            && binding.pendingCompletionNotifyOpenID == nil
    }

    // MARK: - Strict Coding Agent Identification (Shells & Non-Agent Tools Excluded)

    /// Whether `pane` runs a coding agent, and so may get a topic, be mirrored and be typed into.
    /// Only `isAgentRunningInForeground` decides: a label or a title naming an agent proves nothing,
    /// since anyone can rename a tab and whatever runs in it (a remote host behind `ssh`, a log
    /// being tailed) sets the title with an escape sequence.
    static func isAgentCandidatePane(_ pane: TerminalPane) -> Bool {
        isAgentRunningInForeground(pane)
    }

    /// Interpreters an agent installed as a script runs under (`node …/bin/gemini`, `python …/aider`).
    static let agentHostRuntimeNames: Set<String> = ["node", "nodejs", "bun", "deno", "python"]

    /// Whether `name` is an agent's own program name.
    static func isAgentProgramName(_ name: String) -> Bool {
        if let definition = ProgramIconCatalog.definition(for: name), agentGlyphIDs.contains(definition.id) {
            return true
        }
        return matchesAgentHeading(name)
    }

    /// Whether a process is an agent, by its executable and arguments as the kernel reports them:
    /// the agent's own binary, or an interpreter running the agent's script.
    static func isAgentCommandLine(executablePath: String, arguments: [String]) -> Bool {
        guard let command = arguments.first, !command.isEmpty else { return false }
        if isAgentProgramName(command) { return true }
        if ProgramIconCatalog.installedProgramName(executablePath: executablePath).map(isAgentProgramName) == true {
            return true
        }
        guard agentHostRuntimeNames.contains(ProgramIconCatalog.normalized(command)),
              let script = arguments.dropFirst().first(where: { !$0.hasPrefix("-") }) else { return false }
        return isAgentProgramName(URL(fileURLWithPath: script).deletingPathExtension().lastPathComponent)
    }

    /// Whether a process in the pane's foreground group is an agent. The pane's program name is the
    /// group's leader, which hides an agent started by a wrapper script (`claude-vps` runs as
    /// `bash`) or by a package runner (`npx` runs as `node`).
    static func foregroundGroupRunsAgent(_ pane: TerminalPane) -> Bool {
        foregroundGroupRunsAgent(group: pane.foregroundGroup)
    }

    static func foregroundGroupRunsAgent(group: Int32) -> Bool {
        guard group > 0 else { return false }
        var found = false
        withUnsafeMutablePointer(to: &found) { foundPointer in
            _ = tc_process_group_foreach_argv(0, group, { executablePath, count, argv, context in
                guard let context, let argv, count > 0 else { return false }
                let arguments = (0..<Int(count)).compactMap { argv[$0].map { String(cString: $0) } }
                guard FeishuBridgeSyncEngine.isAgentCommandLine(
                    executablePath: executablePath.map { String(cString: $0) } ?? "",
                    arguments: arguments
                ) else { return false }
                context.assumingMemoryBound(to: Bool.self).pointee = true
                return true
            }, foundPointer)
        }
        return found
    }

    /// Resolves the display name of an agent running inside `group` (e.g. when a shell wrapper
    /// script or package runner leads the foreground group), or `nil` if no agent is present.
    static func foregroundGroupAgentDisplayName(group: Int32) -> String? {
        guard group > 0 else { return nil }
        final class NameBox { var name: String? }
        let box = NameBox()
        _ = tc_process_group_foreach_argv(0, group, { executablePath, count, argv, context in
            guard let context, let argv, count > 0 else { return false }
            let arguments = (0..<Int(count)).compactMap { argv[$0].map { String(cString: $0) } }
            let exec = executablePath.map { String(cString: $0) } ?? ""
            guard FeishuBridgeSyncEngine.isAgentCommandLine(executablePath: exec, arguments: arguments) else {
                return false
            }
            let candidates: [String] = [
                arguments.first ?? "",
                ProgramIconCatalog.installedProgramName(executablePath: exec) ?? "",
                arguments.dropFirst().first(where: { !$0.hasPrefix("-") }).map {
                    URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent
                } ?? ""
            ]
            for raw in candidates where !raw.isEmpty {
                if let agent = CodingAgent.detect(programName: raw) ?? CodingAgent.detect(text: raw) {
                    Unmanaged<NameBox>.fromOpaque(context).takeUnretainedValue().name = agent.label
                    return true
                }
                if let def = ProgramIconCatalog.definition(for: raw),
                   FeishuBridgeSyncEngine.agentGlyphIDs.contains(def.id),
                   let displayName = def.displayName {
                    Unmanaged<NameBox>.fromOpaque(context).takeUnretainedValue().name = displayName
                    return true
                }
            }
            return false
        }, Unmanaged.passUnretained(box).toOpaque())
        return box.name
    }

    static func matchesAgentHeading(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.hasPrefix("✳") { return true }

        let lower = trimmed.lowercased()
        for multiWord in ["claude code", "prime agent", "cursor agent"] {
            if lower == multiWord ||
                lower.hasPrefix(multiWord + " ") ||
                lower.hasPrefix(multiWord + " ·") ||
                lower.hasPrefix(multiWord + ":") ||
                lower.hasPrefix(multiWord + " -") ||
                lower.hasPrefix(multiWord + " —") {
                return true
            }
        }

        guard let firstToken = trimmed.split(whereSeparator: { $0.isWhitespace || $0 == "·" || $0 == ":" }).first else {
            return false
        }
        let base = ProgramIconCatalog.normalized(String(firstToken))
        guard !base.isEmpty, !interactiveShellNames.contains(base) else { return false }
        if singleTokenAgentNames.contains(base) {
            return true
        }
        if let def = ProgramIconCatalog.definition(for: base), agentGlyphIDs.contains(def.id) {
            return true
        }
        return false
    }

    /// Resolves the canonical coding-agent program name for transcript/rollout lookup,
    /// falling back from shell-wrapper `pane.programName` (e.g. `bash`/`sh` from
    /// `/bin/sh /usr/bin/command codex`) to OSC `program_status.app`, persisted `agentName`,
    /// or inferred display name.
    static func resolvedAgentProgramName(for pane: TerminalPane, existingAgentName: String?) -> String {
        if CodingAgent.detect(programName: pane.programName) != nil {
            return pane.programName
        }
        for status in pane.statuses.values {
            if let detected = CodingAgent.detect(programName: status.app) ?? CodingAgent.detect(text: status.app) {
                return detected.rawValue
            }
        }
        if let existingAgentName, let detected = CodingAgent.detect(text: existingAgentName) {
            return detected.rawValue
        }
        let displayName = resolveAgentDisplayName(for: pane)
        if let detected = CodingAgent.detect(text: displayName) {
            return detected.rawValue
        }
        return pane.programName
    }

    static func isRecognizedAgentDisplayName(_ name: String?) -> Bool {
        guard let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return false
        }
        let norm = ProgramIconCatalog.normalized(trimmed)
        if interactiveShellNames.contains(norm) || norm == "agent" {
            return false
        }
        if CodingAgent.detect(text: trimmed) != nil || matchesAgentHeading(trimmed) {
            return true
        }
        if let def = ProgramIconCatalog.definition(for: norm), agentGlyphIDs.contains(def.id) {
            return true
        }
        return false
    }

    static func resolveAgentDisplayName(for pane: TerminalPane, preserving existingAgentName: String?) -> String {
        let resolved = resolveAgentDisplayName(for: pane)
        if isRecognizedAgentDisplayName(resolved) {
            return resolved
        }
        if let existingAgentName, isRecognizedAgentDisplayName(existingAgentName) {
            return existingAgentName
        }
        return resolved
    }

    static func resolveAgentDisplayName(for pane: TerminalPane) -> String {
        let normProgram = ProgramIconCatalog.normalized(pane.programName)
        if !interactiveShellNames.contains(normProgram),
           let def = ProgramIconCatalog.definition(for: pane.programName),
           agentGlyphIDs.contains(def.id),
           let displayName = def.displayName {
            return displayName
        }

        if (interactiveShellNames.contains(normProgram) || agentHostRuntimeNames.contains(normProgram)),
           !pane.isForegroundInteractiveShell(),
           let groupAgentName = foregroundGroupAgentDisplayName(group: pane.foregroundGroup) {
            return groupAgentName
        }

        for candidate in [pane.label ?? "", pane.title, pane.reportedTitle] + pane.statuses.values.flatMap({ [$0.app, $0.title] }) {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if trimmed.hasPrefix("✳") {
                return CodingAgent.claude.label
            }
            if let canonicalName = CodingAgent.displayName(matchingPrefix: trimmed) {
                return canonicalName
            }
            let lower = trimmed.lowercased()
            if lower.hasPrefix("gemini") { return "Gemini" }
            if lower.hasPrefix("aider") { return "Aider" }
            if lower.hasPrefix("goose") { return "Goose" }
            if let first = trimmed.split(whereSeparator: { $0.isWhitespace }).first {
                let norm = ProgramIconCatalog.normalized(String(first))
                if let def = ProgramIconCatalog.definition(for: norm),
                   agentGlyphIDs.contains(def.id),
                   let displayName = def.displayName {
                    return displayName
                }
            }
        }

        let fallback = ProgramIconCatalog.displayName(for: pane.programName)
        return fallback.isEmpty ? "Agent" : fallback
    }

    static func resolveActivityStatus(from pane: TerminalPane) -> FeishuAgentActivityState {
        guard !pane.statuses.isEmpty else { return .idle }
        // Priority: blocked (3) > error (4) > working (1) > done (2) > idle (0)
        let priorityOrder: [Int] = [3, 4, 1, 2, 0]
        let chosen = pane.statuses.values.min { lhs, rhs in
            let lRank = priorityOrder.firstIndex(of: lhs.state) ?? priorityOrder.count
            let rRank = priorityOrder.firstIndex(of: rhs.state) ?? priorityOrder.count
            if lRank != rRank { return lRank < rRank }
            return lhs.since > rhs.since
        }
        guard let status = chosen else { return .idle }
        switch status.state {
        case 1: return .working
        case 2: return .done
        case 3: return .blocked
        case 4: return .error
        default: return .idle
        }
    }

    static func resolveEffectiveActivityState(
        from pane: TerminalPane,
        activityLines: [String],
        pendingTurnSentAt: Date?,
        pendingTurnBridgeWindow: TimeInterval = FeishuBridgeSyncEngine.defaultPendingTurnBridgeWindow
    ) -> FeishuAgentActivityState {
        let oscState = resolveActivityStatus(from: pane)
        if oscState != .idle {
            return oscState
        }
        if !activityLines.isEmpty {
            let screen = FeishuViewportExtractor.classifyActivity(from: activityLines)
            if screen.hasInteractivePrompt {
                return .blocked
            }
            if screen.isLikelyWorking {
                return .working
            }
        }
        if let sentAt = pendingTurnSentAt, Date().timeIntervalSince(sentAt) < pendingTurnBridgeWindow {
            return .working
        }
        return .idle
    }

    // MARK: - Capture & Dual-Track Transcript Reading

    func captureTerminalText(from pane: TerminalPane) -> String {
        if let terminalCaptureProvider {
            return terminalCaptureProvider(pane)
        }
        return pane.captureTail(maxRows: Self.defaultTailCaptureRows)
    }

    func viewportSnapshot(for pane: TerminalPane) -> TerminalViewportCursorSnapshot? {
        if let viewportSnapshotProvider {
            return viewportSnapshotProvider(pane)
        }
        return terminalCaptureProvider == nil ? pane.viewportCursorSnapshot() : nil
    }

    func captureScreenCleanLines(from pane: TerminalPane) -> [String] {
        captureScreenOnlyCleanLines(from: pane)
    }

    func captureScreenOnlyCleanLines(from pane: TerminalPane) -> [String] {
        let raw = captureTerminalText(from: pane)
        let snapshot = viewportSnapshot(for: pane)
        return FeishuTerminalOutputSegmenter.extractCleanAndActivityTailLines(
            from: raw,
            viewportSnapshot: snapshot,
            maxActivityLines: 1
        ).cleanLines
    }

    func captureCleanedTerminalLines(from pane: TerminalPane) -> [String] {
        captureCleanedTerminalLinesWithClearCut(from: pane).lines
    }

    func captureCleanedTerminalLinesWithClearCut(
        from pane: TerminalPane,
        applySuppressionLift: Bool = true
    ) -> (lines: [String], sameSessionClearedPrefixCut: Int?) {
        let screenLines = captureScreenOnlyCleanLines(from: pane)
        let read = readTrackAStreamLinesWithCut(for: pane, applySuppressionLift: applySuppressionLift)
        let resolved = resolveStreamLines(
            for: pane,
            screenCleanLines: screenLines,
            trackALines: read.lines,
            sameSessionClearedPrefixCut: read.sameSessionClearedPrefixCut
        )
        return (resolved, read.sameSessionClearedPrefixCut)
    }

    func captureTerminalLinesForSync(from pane: TerminalPane) -> (rawActivityLines: [String], cleanLines: [String]) {
        let raw = captureTerminalText(from: pane)
        let snapshot = viewportSnapshot(for: pane)
        let extracted = FeishuTerminalOutputSegmenter.extractCleanAndActivityTailLines(
            from: raw,
            viewportSnapshot: snapshot,
            maxActivityLines: 24
        )
        let read = readTrackAStreamLinesWithCut(for: pane)
        return (
            extracted.rawActivityLines,
            resolveStreamLines(
                for: pane,
                screenCleanLines: extracted.cleanLines,
                trackALines: read.lines,
                sameSessionClearedPrefixCut: read.sameSessionClearedPrefixCut
            )
        )
    }

    func readTrackAStreamLines(for pane: TerminalPane) -> [String]? {
        readTrackAStreamLinesWithCut(for: pane).lines
    }

    func readTrackAStreamLinesWithCut(
        for pane: TerminalPane,
        applySuppressionLift: Bool = true
    ) -> (lines: [String]?, sameSessionClearedPrefixCut: Int?) {
        let suppression = topicStore.paneStates[pane.id]?.clearedSessionSuppression
        if let trackAStreamLinesProvider {
            let rawLines = trackAStreamLinesProvider(pane)
            var cutIndex: Int? = nil
            if let suppression, let probedKey = sessionIdentityProvider?(pane) {
                switch suppression.evaluate(sessionKey: probedKey, renderedLines: rawLines ?? []) {
                case .suppress:
                    return (nil, nil)
                case .suppressAndReanchor(let newInode, let newOffset):
                    if applySuppressionLift {
                        topicStore.paneStates[pane.id]?.clearedSessionSuppression?.baselineFileInode = newInode
                        topicStore.paneStates[pane.id]?.clearedSessionSuppression?.baselineCommittedOffset = newOffset
                    }
                    return (nil, nil)
                case .liftNewSession:
                    if applySuppressionLift, !(rawLines ?? []).isEmpty {
                        topicStore.paneStates[pane.id]?.clearedSessionSuppression = nil
                        topicStore.paneStates[pane.id]?.resumeSettleUntil = nil
                        cutIndex = 0
                    }
                case .liftSameSession(let cut):
                    cutIndex = cut
                    if applySuppressionLift {
                        topicStore.paneStates[pane.id]?.clearedSessionSuppression = nil
                        topicStore.paneStates[pane.id]?.resumeSettleUntil = nil
                        removeSessionKeyFromRecentlyCleared(probedKey, paneID: pane.id)
                    }
                }
            }
            return (rawLines, cutIndex)
        }
        guard terminalCaptureProvider == nil else { return (nil, nil) }
        let paneProgramName = Self.resolvedAgentProgramName(
            for: pane,
            existingAgentName: topicStore.binding(for: pane.id)?.agentName
        )
        if suppression != nil {
            AgentRegistry.invalidateSessionLocationCaches(pid: pane.controlMetrics.pid, foregroundGroup: pane.foregroundGroup)
        }
        guard let record = Self.readAgentTranscript(
            programName: paneProgramName,
            pid: pane.controlMetrics.pid,
            foregroundGroup: pane.foregroundGroup,
            includeSummary: false,
            includeThinking: env.preferences().showThinkingProcess,
            probeCache: sessionLocationProbeCache,
            allowCachedProbe: suppression == nil
        ) else {
            return (nil, nil)
        }
        var cutIndex: Int? = nil
        if let suppression {
            switch suppression.evaluate(
                sessionKey: record.location.identityKey,
                transcriptPath: record.location.url.path,
                renderedLines: record.reading.lines,
                fileInode: record.reading.fileInode,
                committedOffset: record.reading.committedOffset,
                renderedTurnStartOffsets: record.reading.renderedTurnStartOffsets,
                renderedTurnStartLineIndices: record.reading.renderedTurnStartLineIndices
            ) {
            case .suppress:
                return (nil, nil)
            case .suppressAndReanchor(let newInode, let newOffset):
                if applySuppressionLift {
                    topicStore.paneStates[pane.id]?.clearedSessionSuppression?.baselineFileInode = newInode
                    topicStore.paneStates[pane.id]?.clearedSessionSuppression?.baselineCommittedOffset = newOffset
                }
                return (nil, nil)
            case .liftNewSession:
                if applySuppressionLift, !record.reading.lines.isEmpty {
                    topicStore.paneStates[pane.id]?.clearedSessionSuppression = nil
                    topicStore.paneStates[pane.id]?.resumeSettleUntil = nil
                    cutIndex = 0
                }
            case .liftSameSession(let cut):
                cutIndex = cut
                if applySuppressionLift {
                    topicStore.paneStates[pane.id]?.clearedSessionSuppression = nil
                    topicStore.paneStates[pane.id]?.resumeSettleUntil = nil
                    removeSessionKeyFromRecentlyCleared(record.location.identityKey, paneID: pane.id)
                }
            }
        }
        if applySuppressionLift {
            pane.recordObservedLiveSession(
                agent: record.location.agent,
                sessionID: record.location.sessionID,
                processGroupKey: TerminalPane.foregroundProcessGroupKey(
                    pid: pane.controlMetrics.pid,
                    foregroundGroup: pane.foregroundGroup
                )
            )
            topicStore.recordTrackedTranscriptLocation(
                record.location,
                paneID: pane.id,
                programName: paneProgramName,
                pid: pane.controlMetrics.pid,
                foregroundGroup: pane.foregroundGroup
            )
        }
        return (record.reading.lines, cutIndex)
    }

    nonisolated static func readAgentTranscript(
        programName: String,
        pid: Int32,
        foregroundGroup: Int32,
        includeSummary: Bool = true,
        includeThinking: Bool = false,
        probeCache: FeishuSessionLocationProbeCache? = nil,
        allowCachedProbe: Bool = false
    ) -> (location: AgentSessionLocation, reading: AgentTranscriptReading)? {
        let location: AgentSessionLocation?
        if let probeCache {
            location = probeCache.locate(
                programName: programName,
                pid: pid,
                foregroundGroup: foregroundGroup,
                allowCached: allowCachedProbe
            )
        } else {
            location = AgentRegistry.locateSession(
                programName: programName,
                pid: pid,
                foregroundGroup: foregroundGroup
            )
        }
        guard let location,
              let reading = AgentTranscriptTailReader.shared.read(
                  location,
                  includeSummary: includeSummary,
                  includeThinking: includeThinking
              ) else {
            return nil
        }
        return (location, reading)
    }

    nonisolated static func trailingRawLines(_ rawCapture: String, maxLines: Int) -> String {
        guard maxLines > 0, !rawCapture.isEmpty else { return rawCapture }
        let utf8 = rawCapture.utf8
        var newlineCount = 0
        var idx = utf8.endIndex
        while idx > utf8.startIndex {
            idx = utf8.index(before: idx)
            if utf8[idx] == 0x0A {
                newlineCount += 1
                if newlineCount >= maxLines {
                    let next = utf8.index(after: idx)
                    return String(rawCapture[next...])
                }
            }
        }
        return rawCapture
    }

    /// Resets cached per-session Track A / footer / hook state when a desktop `/clear` switches
    /// the live process to a new conversation whose transcript file does not exist yet.
    private func resetPaneStateForObservedSessionSwitch(
        paneID: UUID,
        previousSessionKey: String,
        newSessionKey: String,
        screenCleanLines: [String],
        now: Date
    ) {
        let previousLocation = topicStore.paneStates[paneID]?.lastSessionLocation?.location
        let previousTrackALines = topicStore.paneStates[paneID]?.lastTrackAStream?.lines ?? []
        let previousFileStamp = previousLocation.flatMap {
            AgentTranscriptTailReader.fileInodeAndSize(atPath: $0.url.path)
        }
        var nextBuffer = topicStore.paneStates[paneID]?.streamBuffer ?? FeishuTerminalStreamBuffer()
        nextBuffer.rebaselineToCurrentHistory(cleanLines: screenCleanLines)
        topicStore.paneStates[paneID, default: FeishuPaneState()].streamBuffer = nextBuffer
        topicStore.clearTrackedTranscriptLocation(for: paneID)
        sessionLocationProbeCache.clear()
        topicStore.paneStates[paneID, default: FeishuPaneState()].clearedSessionSuppression = FeishuClearedSessionSuppression(
            sessionKey: previousSessionKey,
            transcriptPath: previousLocation?.url.path,
            baselineTrackALines: previousTrackALines,
            baselineFileInode: previousFileStamp?.inode,
            baselineCommittedOffset: previousFileStamp?.size,
            clearedAt: now
        )
        if !previousSessionKey.isEmpty {
            topicStore.paneStates[paneID, default: FeishuPaneState()].recentlyClearedSessionKeys.insert(previousSessionKey)
            if let colon = previousSessionKey.firstIndex(of: ":") {
                let rawID = String(previousSessionKey[previousSessionKey.index(after: colon)...])
                if !rawID.isEmpty {
                    topicStore.paneStates[paneID, default: FeishuPaneState()].recentlyClearedSessionKeys.insert(rawID)
                }
            }
        }
        topicStore.paneStates[paneID]?.lastTrackAStream = nil
        topicStore.paneStates[paneID]?.latestUsage = nil
        topicStore.paneStates[paneID]?.lastCompletedTurnElapsedSeconds = nil
        topicStore.paneStates[paneID]?.hookTurnEndedAt = nil
        topicStore.paneStates[paneID]?.didSplitAfterProactiveSendInCurrentTurn = false
        topicStore.paneStates[paneID]?.lastCompletedTailCardID = nil
        topicStore.paneStates[paneID]?.pendingUnsyncedDesktopCards.removeAll()
        topicStore.paneStates[paneID]?.activeAgentSessionKey = newSessionKey
        topicStore.paneStates[paneID]?.lastSessionObservedAt = now
        topicStore.paneStates[paneID]?.resumeSettleUntil = now.addingTimeInterval(2.5)
        topicStore.paneStates[paneID]?.lastTurnOutputAt = nil
        topicStore.paneStates[paneID, default: FeishuPaneState()].awaitingPostClearTurnOutput = true
        topicStore.paneStates[paneID, default: FeishuPaneState()].hasObservedPostClearContentOutput = false
        topicStore.paneStates[paneID, default: FeishuPaneState()].lastObservedTurnText = ""
        topicStore.paneStates[paneID, default: FeishuPaneState()].observedOSCWorking = false
        let nextIdleGen = (topicStore.paneStates[paneID]?.scheduledIdleSettleGeneration ?? 0) &+ 1
        let nextPostGen = (topicStore.paneStates[paneID]?.scheduledPostCompletionRecheckGeneration ?? 0) &+ 1
        let nextRateGen = (topicStore.paneStates[paneID]?.scheduledRateLimitRetryGeneration ?? 0) &+ 1
        topicStore.paneStates[paneID, default: FeishuPaneState()].scheduledIdleSettleGeneration = nextIdleGen
        topicStore.paneStates[paneID, default: FeishuPaneState()].scheduledPostCompletionRecheckGeneration = nextPostGen
        topicStore.paneStates[paneID, default: FeishuPaneState()].scheduledRateLimitRetryGeneration = nextRateGen
        env.onPaneStateCleared(paneID)
    }

    /// True during a brief 5-second window after desktop interaction, rate-limited by a 3-second
    /// cooldown (`lastDesktopFDProbeAt`) so continuous typing, clicking, or scrolling in the same
    /// session preserves the 12s FD cache TTL instead of rescanning on every tick.
    func hasRecentDesktopInteractionNeedingProbe(for pane: TerminalPane, now: Date) -> Bool {
        guard let desktopAt = pane.lastDesktopInteractionAt else { return false }
        let elapsed = now.timeIntervalSince(desktopAt)
        guard elapsed >= 0 && elapsed < 5.0 else { return false }
        let state = topicStore.paneStates[pane.id]
        if let lastFDProbe = state?.lastDesktopFDProbeAt,
           now.timeIntervalSince(lastFDProbe) < 3.0 {
            return false
        }
        return true
    }

    func resolveStreamLines(
        for pane: TerminalPane,
        screenCleanLines: [String],
        trackALines freshTrackALines: [String]?,
        precomputedPromptLines: [String]? = nil,
        sameSessionClearedPrefixCut: Int? = nil
    ) -> [String] {
        let wasUsingTrackA = topicStore.paneStates[pane.id]?.lastTrackAStream != nil
        let effectiveFreshTrackA: [String]? = freshTrackALines.flatMap { lines in
            // If Track A located a file that currently yields zero rendered lines (brand-new session
            // before first turn flush, or an unrecognized future transcript schema), stay safely on
            // Track B (PTY) instead of blanking out the Feishu card until Track A produces content.
            (!lines.isEmpty || wasUsingTrackA) ? lines : nil
        }
        let trackALines: [String]
        if let effectiveFreshTrackA {
            topicStore.paneStates[pane.id, default: FeishuPaneState()].lastTrackAStream = (effectiveFreshTrackA, pane.foregroundGroup)
            if !wasUsingTrackA, var existingBuf = topicStore.paneStates[pane.id]?.streamBuffer {
                if let cut = sameSessionClearedPrefixCut {
                    // Suppression lifted because a genuinely new post-clear session (`cut == 0`) or
                    // a new user turn in the same cleared file (`cut > 0`) appeared: baseline out
                    // `..<cut` (or `[]` for `cut == 0`) so ONLY the post-clear turn(s) stream,
                    // even when 2+ post-clear turns arrive in a single tick.
                    if cut > 0 && cut <= effectiveFreshTrackA.count {
                        let prefix = Array(effectiveFreshTrackA[..<cut])
                        if existingBuf.segmentCardIDs.isEmpty {
                            existingBuf.rebaselineToCurrentHistory(cleanLines: prefix)
                        } else {
                            existingBuf.rebaselinePrefixPreservingCards(prefix)
                        }
                    } else if existingBuf.segmentCardIDs.isEmpty {
                        existingBuf.rebaselineToCurrentHistory(cleanLines: [])
                    } else {
                        existingBuf.transitionInitialUnsealedCardToTrackA()
                    }
                    topicStore.paneStates[pane.id]?.streamBuffer = existingBuf
                } else if topicStore.paneStates[pane.id]?.awaitingRevivedTrackABaseline == true {
                    // Defer baseline decision to `syncPane` so historical Track A lines on a revived
                    // topic are absorbed into baseline instead of wiping `baselineLines` and replaying.
                    topicStore.paneStates[pane.id, default: FeishuPaneState()].pendingRevivedTrackATransition = true
                } else if FeishuTerminalOutputSegmenter.countTopLevelUserPrompts(in: effectiveFreshTrackA) >= 2 {
                    if existingBuf.segmentCardIDs.isEmpty {
                        // Multi-turn Track A history appearing when no active segment card exists (e.g.
                        // after `/clear`, `/resume`, or a transient Track B fallback) must absorb into
                        // baseline rather than wiping `baselineLines` and replaying historical turns.
                        existingBuf.rebaselineToCurrentHistory(cleanLines: effectiveFreshTrackA)
                    } else if let lastPromptIdx = FeishuTerminalOutputSegmenter.lastTopLevelUserPromptIndex(in: effectiveFreshTrackA),
                              lastPromptIdx > 0 {
                        // An active turn card already exists (e.g. new prompt after `/clear` into an
                        // agent that kept appending to the same transcript file): keep the card and
                        // baseline out all earlier historical turns so only the latest turn streams.
                        existingBuf.rebaselinePrefixPreservingCards(Array(effectiveFreshTrackA[..<lastPromptIdx]))
                    } else {
                        existingBuf.transitionInitialUnsealedCardToTrackA()
                    }
                    topicStore.paneStates[pane.id]?.streamBuffer = existingBuf
                } else {
                    existingBuf.transitionInitialUnsealedCardToTrackA()
                    topicStore.paneStates[pane.id]?.streamBuffer = existingBuf
                }
            }
            trackALines = effectiveFreshTrackA
        } else if let previous = topicStore.paneStates[pane.id]?.lastTrackAStream,
                  trackAStreamLinesProvider != nil || previous.foregroundGroup == pane.foregroundGroup {
            trackALines = previous.lines
        } else {
            topicStore.paneStates[pane.id]?.lastTrackAStream = nil
            return screenCleanLines
        }
        let promptLines = precomputedPromptLines ?? Self.liveInteractivePromptLines(in: screenCleanLines)
        return Self.appendLiveInteractivePromptLines(promptLines, to: trackALines)
    }

    nonisolated static func liveInteractivePromptLines(in screenCleanLines: [String]) -> [String] {
        let tail = Array(screenCleanLines.suffix(30))
        let classified = FeishuOutputClassifier.classifyNormalizedLines(tail)
        guard let lastPrompt = classified.blocks.lastIndex(where: { $0.category == .interactivePrompt }) else {
            return []
        }
        // Only a prompt that is still the last substantive thing on screen is live.
        let trailing = classified.blocks[(lastPrompt + 1)...]
        guard trailing.allSatisfy({ $0.category == .chromeNoise || $0.category == .interactivePrompt }) else {
            return []
        }
        return classified.blocks[...lastPrompt]
            .reversed()
            .prefix { $0.category == .interactivePrompt }
            .reversed()
            .flatMap(\.lines)
    }

    private nonisolated static let markdownLinkComparisonRegex: NSRegularExpression = compileStaticRegex(
        #"\[([^\]]+)\]\([^\)]+\)"#
    )

    /// Appends live Track B interactive prompt lines onto Track A while avoiding duplicating text
    /// that is already present at the tail of Track A's current assistant reply (including across
    /// ANSI-stripped Markdown syntax like backticks/bold/links and narrow-terminal soft wraps).
    nonisolated static func appendLiveInteractivePromptLines(
        _ promptLines: [String],
        to trackALines: [String]
    ) -> [String] {
        var trimmedPrompt = promptLines
        while trimmedPrompt.first?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
            trimmedPrompt.removeFirst()
        }
        while trimmedPrompt.last?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
            trimmedPrompt.removeLast()
        }
        guard !trimmedPrompt.isEmpty else { return trackALines }

        let trailingCompact = normalizedTrailingTrackAReplyForPromptDedup(
            in: trackALines,
            maxNonEmptyLines: max(trimmedPrompt.count * 4, 32)
        )
        if !trailingCompact.isEmpty {
            for prefixCount in stride(from: trimmedPrompt.count, through: 1, by: -1) {
                let prefixCompact = normalizedPromptDedupText(Array(trimmedPrompt.prefix(prefixCount)))
                guard !prefixCompact.isEmpty else { continue }
                if prefixCount < trimmedPrompt.count && prefixCompact.count < 6 {
                    continue
                }
                if trailingCompact.hasSuffix(prefixCompact) {
                    if prefixCount == trimmedPrompt.count {
                        return trackALines
                    }
                    var remaining = Array(trimmedPrompt.dropFirst(prefixCount))
                    while remaining.first?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
                        remaining.removeFirst()
                    }
                    return remaining.isEmpty ? trackALines : trackALines + [""] + remaining
                }
            }
        }
        return trackALines + [""] + trimmedPrompt
    }

    private nonisolated static func normalizedTrailingTrackAReplyForPromptDedup(
        in trackALines: [String],
        maxNonEmptyLines: Int
    ) -> String {
        guard !trackALines.isEmpty else { return "" }
        let turnStart = FeishuTerminalOutputSegmenter.lastTopLevelUserPromptIndex(in: trackALines)
            .map { $0 + 1 } ?? 0
        guard turnStart < trackALines.count else { return "" }

        // Only inspect assistant reply lines AFTER the last tool call / user prompt in the current turn,
        // so an earlier turn's text or pre-tool text can never suppress a new tool-approval prompt.
        var replyStart = turnStart
        for idx in stride(from: trackALines.count - 1, through: turnStart, by: -1) {
            let line = trackALines[idx]
            if !line.hasPrefix(" "), !line.hasPrefix("\t"),
               line.hasPrefix("●") || line.hasPrefix("⏺") {
                let rest = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
                if FeishuTerminalOutputSegmenter.isToolHeaderBody(rest) {
                    replyStart = idx + 1
                    break
                }
            }
        }
        guard replyStart < trackALines.count else { return "" }

        var tailNonEmpty: [String] = []
        tailNonEmpty.reserveCapacity(min(maxNonEmptyLines, trackALines.count - replyStart))
        for idx in stride(from: trackALines.count - 1, through: replyStart, by: -1) {
            let line = trackALines[idx]
            if line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
            tailNonEmpty.append(line)
            if tailNonEmpty.count >= maxNonEmptyLines { break }
        }
        guard !tailNonEmpty.isEmpty else { return "" }
        tailNonEmpty.reverse()
        return normalizedPromptDedupText(tailNonEmpty)
    }

    private nonisolated static func normalizedPromptDedupText(_ lines: [String]) -> String {
        var compact = ""
        compact.reserveCapacity(lines.reduce(0) { $0 + $1.count })
        for raw in lines {
            var line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            if let boxed = FeishuTerminalOutputSegmenter.extractBoxedCalloutInner(line) {
                line = boxed
            }
            if line.hasPrefix("● ") || line.hasPrefix("⏺ ") || line.hasPrefix("• ") {
                line = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            }
            if line.contains("](") {
                let ns = line as NSString
                line = markdownLinkComparisonRegex.stringByReplacingMatches(
                    in: line,
                    range: NSRange(location: 0, length: ns.length),
                    withTemplate: "$1"
                )
            }
            line = line
                .replacingOccurrences(of: "`", with: "")
                .replacingOccurrences(of: "**", with: "")
                .replacingOccurrences(of: "__", with: "")
                .replacingOccurrences(of: "~~", with: "")
            for scalar in line.lowercased().unicodeScalars {
                if !CharacterSet.whitespacesAndNewlines.contains(scalar) && scalar.value != 0x00A0 {
                    compact.unicodeScalars.append(scalar)
                }
            }
        }
        return compact
    }

    func extractActiveTurnTranscript(
        for pane: TerminalPane,
        turnStartedAt: Date?
    ) -> FeishuTrackATranscript? {
        let candidate: (transcript: FeishuTrackATranscript, modifiedAt: Date)?
        if let provider = transcriptExtractorProvider {
            candidate = provider(pane)
        } else if terminalCaptureProvider == nil {
            candidate = Self.readAgentTranscript(
                programName: pane.programName,
                pid: pane.controlMetrics.pid,
                foregroundGroup: pane.foregroundGroup,
                includeSummary: true,
                probeCache: sessionLocationProbeCache,
                allowCachedProbe: true
            ).flatMap { record in record.reading.summary.map { ($0, record.reading.modifiedAt) } }
        } else {
            return nil
        }
        return Self.filterActiveTurnTranscript(candidate, turnStartedAt: turnStartedAt)
    }

    nonisolated static func filterActiveTurnTranscript(
        _ candidate: (transcript: FeishuTrackATranscript, modifiedAt: Date)?,
        turnStartedAt: Date?
    ) -> FeishuTrackATranscript? {
        guard let candidate else { return nil }
        if let turnStartedAt, candidate.modifiedAt < turnStartedAt.addingTimeInterval(-1.0) {
            return nil
        }
        return candidate.transcript
    }

    static func looksLikeResumedSessionOnBind(cleanLines: [String], rawActivityLines: [String] = []) -> Bool {
        if FeishuTerminalOutputSegmenter.isInteractiveResumePickerScreen(cleanLines)
            || FeishuTerminalOutputSegmenter.containsSlashResumePrompt(in: cleanLines)
            || FeishuTerminalOutputSegmenter.countTopLevelUserPrompts(in: cleanLines) >= 2 {
            return true
        }
        for line in cleanLines.prefix(12) + rawActivityLines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let lower = trimmed.lowercased()
            if CodingAgent.matchesResumedCommand(lower) || lower.contains("traecli resume") {
                return true
            }
        }
        return false
    }

    func minPatchIntervalElapsed(for paneID: UUID, now: Date = Date()) -> Bool {
        guard let lastPatch = topicStore.paneStates[paneID]?.lastPatchTime else { return true }
        return now.timeIntervalSince(lastPatch) >= minPatchInterval
    }

    func isGroupConversation(chatType: String?, chatID: String?) -> Bool {
        let prefs = env.preferences()
        let boundMode = env.boundChatMode()
        if let rawType = chatType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !rawType.isEmpty {
            if rawType == "p2p" { return false }
            if rawType == "group" || rawType.contains("group") || rawType == "topic" { return true }
        }
        if let cid = chatID?.trimmingCharacters(in: .whitespacesAndNewlines), !cid.isEmpty {
            if env.discoveredChats().contains(where: { $0.id == cid }) {
                return true
            }
            if prefs.effectiveReceiveIDType == .openID || boundMode == "p2p" {
                return false
            }
            return true
        }
        return !(prefs.effectiveReceiveIDType == .openID || boundMode == "p2p")
    }

    /// Without the all-messages scope Feishu only delivers group messages that @mention the bot.
    var groupMentionScopeMissing: Bool { env.hasGroupAllMessageScope() != true }

    /// Whether group members must @mention the bot: always without the all-messages scope or with
    /// mention-free messages off, and in a group whose other bots this one yields to.
    func groupRequiresBotMention(isGroup: Bool, chatID: String? = nil) async -> Bool {
        guard isGroup else { return false }
        let prefs = env.preferences()
        if env.hasGroupAllMessageScope() != true || !prefs.groupMentionFree { return true }
        guard let chatID, let others = await groupBotRoster.otherBots(inChat: chatID), !others.isEmpty else { return false }
        return !(topicStore.primaryBotOverride(forChat: chatID) ?? FeishuFixedBehavior.actsAsPrimaryWithoutAGroupChoice)
    }

    func webTerminalCardOptions(
        for paneID: UUID,
        chatType: String?,
        chatID: String?
    ) -> (url: String?, enableCallback: Bool) {
        let isGroup = isGroupConversation(chatType: chatType, chatID: chatID)
        return webTerminalHost.cardOptions(for: paneID, isGroup: isGroup, preferences: env.preferences())
    }

    /// Whether the agent `binding` mirrors is gone from `pane`: no agent holds its foreground, and
    /// Fugue is not waiting for one it launched there itself. Whatever else runs in the pane, a
    /// shell or another program, must not be mirrored or typed into.
    static func hasAgentProcessExited(
        pane: TerminalPane,
        binding: FeishuTopicBinding,
        now: Date = Date(),
        isAwaitingLaunchConfirmation: Bool = false
    ) -> Bool {
        if pane.isClosed || pane.exited != nil {
            return true
        }
        guard pane.controlMetrics.pid > 0 else {
            return false
        }
        if isAgentRunningInForeground(pane) {
            return false
        }
        // Before declaring an agent exited (which immediately archives the topic and marks Feishu
        // cards "Exited"), re-check the kernel foreground process live so stale cached `programName`
        // or `lastProcessSnapshot` (e.g. right after AGY startup or `/clear` drops OSC status to idle)
        // never triggers a false exit.
        if let live = pane.liveForegroundProcessForAgentCheck() {
            let liveProgram = ProgramIconCatalog.normalized(live.program)
            if !interactiveShellNames.contains(liveProgram), isAgentProgramName(live.program) {
                return false
            }
            if !live.interactiveShell && foregroundGroupRunsAgent(group: live.foregroundGroup) {
                return false
            }
        }
        if isAwaitingLaunchConfirmation && binding.hasObservedForegroundAgent != true {
            return false
        }
        return !isAwaitingLaunchedAgent(binding: binding, now: now)
    }

    /// Whether Fugue typed an agent's launch command for `binding` so recently that the agent may
    /// not hold the foreground yet. The wait ends once the agent has been seen there.
    static func isAwaitingLaunchedAgent(binding: FeishuTopicBinding, now: Date = Date()) -> Bool {
        guard binding.hasObservedForegroundAgent != true, let launchedAt = binding.launchedFromShellAt else {
            return false
        }
        return now.timeIntervalSince(launchedAt) < shellLaunchGraceWindow
    }

    /// Whether `pane` may be mirrored now: an agent runs in it, or it is bound and its agent has
    /// not exited (Fugue may still be waiting for the agent it launched there).
    func paneHostsAgent(_ pane: TerminalPane) -> Bool {
        guard let binding = topicStore.binding(for: pane.id) else { return Self.isAgentCandidatePane(pane) }
        return !Self.hasAgentProcessExited(
            pane: pane,
            binding: binding,
            isAwaitingLaunchConfirmation: env.isAwaitingLaunchConfirmation(pane.id)
        )
    }

    // MARK: - Card Send Failures

    enum SendFailureKind: Equatable {
        /// Worth trying again later: Feishu's rate limit, the network, a server error.
        case retryLater
        /// Feishu turned the request down and will again: the card was recalled, or its content
        /// is not accepted.
        case rejected
    }

    /// Feishu's "too many requests" codes: the app-wide limit and the message API's own.
    static let rateLimitErrorCodes: Set<Int> = [99991400, 230020, 11232, 11233, 11247]
    /// Rejected patches in a row after which a card is given up on.
    static let maxCardPatchRejections = 3
    static let sendRetryBaseDelay: TimeInterval = 2
    static let sendRetryMaxDelay: TimeInterval = 60

    /// Whether trying a failed send again can help. The transport reports Feishu's own error code
    /// when the response carried one and -1 otherwise, and drops the HTTP status, so only a known
    /// code other than a rate limit counts as a rejection. Everything else (no code, a network
    /// error) is retried later.
    static func classifySendFailure(_ error: Error) -> SendFailureKind {
        guard case let FeishuBridgeError.apiError(code, _) = error, code > 0 else { return .retryLater }
        return rateLimitErrorCodes.contains(code) ? .retryLater : .rejected
    }

    /// The wait after `failures` failed sends in a row: 2 s, doubling, at most a minute.
    static func sendRetryDelay(afterFailures failures: Int) -> TimeInterval {
        min(sendRetryMaxDelay, sendRetryBaseDelay * pow(2, Double(min(max(failures, 1), 16) - 1)))
    }

    /// Records that sending a card for `paneID` failed and sets the wait before the next attempt.
    /// `cardID` is the card whose patch failed, nil for a new card. A card Feishu keeps rejecting
    /// is given up on and taken out of `buffer`, so the next pass sends its segment as a new card
    /// instead of failing on the same card for good.
    func noteCardSendFailure(
        _ error: Error,
        cardID: String?,
        paneID: UUID,
        buffer: inout FeishuTerminalStreamBuffer,
        now: Date = Date()
    ) {
        var failure = topicStore.paneStates[paneID]?.sendFailure ?? FeishuCardSendFailure()
        if failure.cardID != cardID {
            failure.cardID = cardID
            failure.rejections = 0
        }
        failure.attempts += 1
        if cardID != nil, Self.classifySendFailure(error) == .rejected {
            failure.rejections += 1
        }
        if let cardID, failure.rejections >= Self.maxCardPatchRejections {
            buffer.abandonCard(cardID)
            topicStore.paneStates[paneID]?.sendFailure = nil
            FeishuBridgeLogger.sync.warning("Gave up on card \(cardID, privacy: .public) after \(failure.rejections) rejected updates; its output continues on a new card")
            return
        }
        failure.retryAt = now.addingTimeInterval(Self.sendRetryDelay(afterFailures: failure.attempts))
        topicStore.paneStates[paneID, default: FeishuPaneState()].sendFailure = failure
    }

    // MARK: - Topic Root & Exit Card Patching

    enum TopicTitleUpdateError: LocalizedError, Equatable {
        case emptyTitle
        case notBound
        case paneBusy
        case noRootMessage

        var errorDescription: String? {
            switch self {
            case .emptyTitle:
                return L("Topic title cannot be empty.")
            case .notBound:
                return L("This terminal pane is not bound to a Feishu topic.")
            case .paneBusy:
                return L("The terminal pane is currently busy; try updating the topic title again.")
            case .noRootMessage:
                return L("This bound topic has no root card message to update.")
            }
        }
    }

    private func buildTopicRootCardData(
        for binding: FeishuTopicBinding,
        rootMessageID rid: String,
        activityState: FeishuAgentActivityState
    ) async throws -> Data {
        let prefs = env.preferences()
        let allowInbound = prefs.allowInboundControl
        let chatID = binding.rootChatsByMessageID?[rid] ?? (rid == binding.rootMessageID ? binding.chatID : nil)
        let chatType = binding.rootChatTypesByMessageID?[rid] ?? (rid == binding.rootMessageID ? binding.chatType : nil)
        let isGroup = isGroupConversation(chatType: chatType, chatID: chatID)
        let requiresMention = await groupRequiresBotMention(isGroup: isGroup, chatID: chatID)
        let webOpts: (url: String?, enableCallback: Bool) = activityState == .exited
            ? (nil, false)
            : webTerminalCardOptions(for: binding.paneID, chatType: chatType, chatID: chatID)
        return try FeishuStreamingCardBuilder.buildTopicRootCardData(
            agentName: binding.agentName,
            tabTitle: binding.tabTitle,
            workspaceName: binding.workspaceName,
            displayPath: binding.displayPath,
            activityState: activityState,
            blockID: binding.blockID,
            allowInboundControl: allowInbound,
            webTerminalURL: webOpts.url,
            enableWebTerminalCallback: webOpts.enableCallback,
            enableShareToGroupCallback: activityState != .exited && allowInbound,
            requiresGroupBotMention: requiresMention,
            botMentionName: env.botDisplayName(),
            mentionScopeMissing: groupMentionScopeMissing,
            layout: binding.layout(forRoot: rid),
            customTitle: binding.customTopicTitle
        )
    }

    func patchAllTopicRootCards(
        for binding: FeishuTopicBinding,
        activityState: FeishuAgentActivityState
    ) async {
        let prefs = env.preferences()
        for rid in binding.allRootMessageIDs where rid != binding.streamingMessageID || activityState == .exited {
            let rootData: Data
            do {
                rootData = try await buildTopicRootCardData(
                    for: binding,
                    rootMessageID: rid,
                    activityState: activityState
                )
            } catch {
                FeishuBridgeLogger.sync.warning("Failed to build topic root card: \(error.localizedDescription, privacy: .public)")
                continue
            }
            do {
                try await messaging.patchCard(
                    messageID: rid,
                    cardData: rootData,
                    preferences: prefs
                )
            } catch {
                FeishuBridgeLogger.sync.warning("Failed to patch topic root card: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Updates the topic root card title for the active Feishu topic bound to `paneID`.
    /// Truncates the title to `FeishuScheduleTitleTemplate.maxRenderedLength` (120 chars), patches the
    /// root card(s) via the existing card-patch path, and persists `customTopicTitle` so later syncs preserve it.
    func updateTopicRootTitle(
        paneID: UUID,
        title rawTitle: String
    ) async throws -> (binding: FeishuTopicBinding, updatedRootMessageIDs: [String]) {
        let normalizedTitle = FeishuStreamingCardBuilder.truncatedTopicTitle(rawTitle)
        guard !normalizedTitle.isEmpty else {
            throw TopicTitleUpdateError.emptyTitle
        }
        guard topicStore.binding(for: paneID) != nil else {
            throw TopicTitleUpdateError.notBound
        }
        guard await topicStore.waitForPaneIdleAndLock(
            paneID,
            holder: "updateTopicRootTitle",
            timeout: topicStore.inboundPaneLockTimeout
        ) else {
            throw TopicTitleUpdateError.paneBusy
        }
        defer { topicStore.unlockPane(paneID) }

        guard var binding = topicStore.binding(for: paneID) else {
            throw TopicTitleUpdateError.notBound
        }
        let rootIDs = binding.allRootMessageIDs
        guard !rootIDs.isEmpty else {
            throw TopicTitleUpdateError.noRootMessage
        }

        let prefs = env.preferences()
        binding.customTopicTitle = normalizedTitle
        binding.lastUpdatedAt = Date()

        var updatedRootIDs: [String] = []
        for rid in rootIDs {
            let rootData = try await buildTopicRootCardData(
                for: binding,
                rootMessageID: rid,
                activityState: binding.activityState
            )
            do {
                try await messaging.patchCard(
                    messageID: rid,
                    cardData: rootData,
                    preferences: prefs
                )
                updatedRootIDs.append(rid)
            } catch {
                if rid == binding.rootMessageID {
                    throw error
                }
                FeishuBridgeLogger.sync.warning("Failed to patch secondary topic root card \(rid, privacy: .public) title: \(error.localizedDescription, privacy: .public)")
            }
        }

        topicStore.setBinding(binding, for: paneID)
        topicStore.persistBindings(immediate: true)
        return (binding, updatedRootIDs)
    }

    func patchExitedCards(
        for binding: FeishuTopicBinding,
        buffer: FeishuTerminalStreamBuffer?,
        livePane: TerminalPane?,
        prefetchedExitText: String? = nil,
        alreadyCheckedExitCache: Bool = true
    ) async {
        let prefs = env.preferences()
        let allowInbound = prefs.allowInboundControl
        let displayOptions = prefs.outputDisplayOptions
        await patchAllTopicRootCards(for: binding, activityState: .exited)

        if var mutableBuffer = buffer, let preIngestTailCardID = mutableBuffer.segmentCardIDs.last {
            let preIngestCardCount = mutableBuffer.segmentCardIDs.count
            let preIngestCompactedCount = mutableBuffer.compactedSegmentCount
            let preIngestIsSealed = mutableBuffer.sealedCardIDs.contains(preIngestTailCardID)
            let preIngestParsed = mutableBuffer.lastSentPayloadByCardID[preIngestTailCardID]
                .flatMap(FeishuTopicStore.parseSegmentPayloadSignature)

            let finalSegments: [FeishuClassifiedSegment]
            if let pane = livePane {
                let cleanLines = captureCleanedTerminalLines(from: pane)
                let rawDelta = mutableBuffer.ingest(cleanLines: cleanLines)
                if mutableBuffer.didResetOnLastIngest || mutableBuffer.segmentCardIDs.isEmpty {
                    finalSegments = []
                } else {
                    let delta = Self.stripLeadingShellLaunchEcho(from: rawDelta, launchCommand: binding.turnLaunchCommand)
                    finalSegments = FeishuOutputClassifier.segmentClassifiedForFeishuCards(
                        lines: delta,
                        displayOptions: displayOptions
                    )
                }
            } else {
                finalSegments = []
            }

            let usePreIngestSnapshot = mutableBuffer.didResetOnLastIngest || mutableBuffer.segmentCardIDs.isEmpty
            let tailCardID = usePreIngestSnapshot
                ? preIngestTailCardID
                : (mutableBuffer.segmentCardIDs.last ?? preIngestTailCardID)
            let isSealed = usePreIngestSnapshot
                ? preIngestIsSealed
                : mutableBuffer.sealedCardIDs.contains(tailCardID)
            if !isSealed {
                let segNumber = usePreIngestSnapshot
                    ? (preIngestCompactedCount + preIngestCardCount)
                    : (mutableBuffer.compactedSegmentCount + mutableBuffer.segmentCardIDs.count)
                let prevParsed: (segmentIndex: Int, pendingPrompt: String?, mentionOpenID: String?, terminalText: String)?
                if let inMemory = (usePreIngestSnapshot
                    ? nil
                    : mutableBuffer.lastSentPayloadByCardID[tailCardID].flatMap(FeishuTopicStore.parseSegmentPayloadSignature))
                    ?? preIngestParsed {
                    prevParsed = inMemory
                } else if tailCardID == binding.streamingMessageID {
                    prevParsed = await topicStore.recoverPersistedTail(
                        for: binding,
                        prefetchedExitText: prefetchedExitText,
                        alreadyCheckedExitCache: alreadyCheckedExitCache
                    )
                } else {
                    prevParsed = nil
                }
                let resolvedText: String
                let resolvedVisibleItems: [FeishuClassifiedCoalescedItem]?
                if !finalSegments.isEmpty {
                    let activeCount = usePreIngestSnapshot ? preIngestCardCount : mutableBuffer.segmentCardIDs.count
                    let targetIdx = min(max(0, activeCount - 1), finalSegments.count - 1)
                    resolvedText = finalSegments[targetIdx].text
                    resolvedVisibleItems = finalSegments[targetIdx].visibleItems
                } else {
                    resolvedText = prevParsed?.terminalText ?? ""
                    resolvedVisibleItems = nil
                }
                do {
                    let segData = try FeishuStreamingCardBuilder.buildTerminalSegmentCardData(
                        agentName: binding.agentName,
                        tabTitle: binding.tabTitle,
                        displayPath: binding.displayPath,
                        activityState: .exited,
                        terminalText: resolvedText,
                        segmentIndex: segNumber,
                        isSealed: false,
                        pendingPrompt: resolvedText.isEmpty ? binding.pendingTurnPrompt : nil,
                        blockID: binding.blockID,
                        allowInboundControl: allowInbound,
                        mentionOpenID: prevParsed?.mentionOpenID,
                        preclassifiedVisibleItems: resolvedVisibleItems,
                        displayOptions: displayOptions
                    )
                    try await messaging.patchCard(
                        messageID: tailCardID,
                        cardData: segData,
                        preferences: prefs
                    )
                } catch {
                    FeishuBridgeLogger.sync.warning("Failed to patch exited segment tail card: \(error.localizedDescription, privacy: .public)")
                }
            }
        } else if !binding.streamingMessageID.isEmpty,
                  !binding.isKnownRootMessageID(binding.streamingMessageID) {
            let parsed = await topicStore.recoverPersistedTail(
                for: binding,
                prefetchedExitText: prefetchedExitText,
                alreadyCheckedExitCache: alreadyCheckedExitCache
            )
            let segNumber = parsed?.segmentIndex ?? 1
            let resolvedText = parsed?.terminalText ?? ""
            let pending = resolvedText.isEmpty ? (parsed?.pendingPrompt ?? binding.pendingTurnPrompt) : nil
            do {
                let segData = try FeishuStreamingCardBuilder.buildTerminalSegmentCardData(
                    agentName: binding.agentName,
                    tabTitle: binding.tabTitle,
                    displayPath: binding.displayPath,
                    activityState: .exited,
                    terminalText: resolvedText,
                    segmentIndex: segNumber,
                    isSealed: false,
                    pendingPrompt: pending,
                    blockID: binding.blockID,
                    allowInboundControl: allowInbound,
                    mentionOpenID: parsed?.mentionOpenID,
                    displayOptions: displayOptions
                )
                try await messaging.patchCard(
                    messageID: binding.streamingMessageID,
                    cardData: segData,
                    preferences: prefs
                )
            } catch {
                FeishuBridgeLogger.sync.warning("Failed to patch exited persisted segment card: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Ends the pane's topic: archives its binding for a later resume and, with `patchCards`, marks
    /// its cards exited. Returns false, having done nothing, when the pane stayed busy for
    /// `lockTimeout`. `reason` goes to the log, which is how a card that turned "Exited" is traced.
    @discardableResult
    func finalizeExitedTopic(
        paneID: UUID,
        livePane: TerminalPane?,
        patchCards: Bool = true,
        lockTimeout: TimeInterval? = nil,
        reason: String = #function
    ) async -> Bool {
        guard await topicStore.waitForPaneIdleAndLock(paneID, holder: "finalizeExitedTopic (\(reason))", timeout: lockTimeout) else {
            return false
        }
        defer { topicStore.unlockPane(paneID) }
        guard let binding = topicStore.removeBinding(for: paneID) else { return true }
        FeishuBridgeLogger.sync.notice("Ending the topic of pane \(paneID.uuidString, privacy: .public) (\(reason, privacy: .public)); live pane: \(livePane != nil), cards marked exited: \(patchCards)")
        // If another live pane has already revived and taken over this Feishu topic root, clean up
        // the dead stale pane locally without re-archiving or patching the live topic to `.exited`.
        let rootOwnedByAnotherLivePane = !binding.rootMessageID.isEmpty
            && topicStore.boundTopics.values.contains { other in
                other.paneID != paneID
                    && other.rootMessageID == binding.rootMessageID
                    && self.locatePane(other.paneID) != nil
            }
        if !rootOwnedByAnotherLivePane {
            topicStore.archiveBindingForResume(
                binding,
                livePane: livePane,
                sessionIdentityProvider: sessionIdentityProvider
            )
        }
        // Persist the tab's last known agent onto its flat group binding (if any) before clearing state
        // so future relaunches survive multiple restarts even if the archive falls out of lookup range.
        let exitAgentCandidate = topicStore.archivedBindingsByPaneID[paneID]?.agentName
            ?? binding.agentName
        recordGroupBindingLastAgent(exitAgentCandidate, sessionKey: binding.agentSessionKey, forPane: paneID)
        let removedBuffer = clearPaneState(for: paneID)
        let prefetchedExitText = await topicStore.exitCacheStore.takeAndDelete(
            for: paneID,
            needRead: !rootOwnedByAnotherLivePane && !FeishuTopicStore.bufferHasRecoverableRawTail(removedBuffer)
        )
        webTerminalHost.revoke(paneID: paneID)
        authPolicy.pruneGrants(
            forClosedPaneIDs: [paneID],
            preferences: env.preferences(),
            updatePreferences: env.updatePreferences
        )
        if !rootOwnedByAnotherLivePane {
            topicStore.recordExitedRootMessageIDs(binding.allRootMessageIDs)
        }
        if let pane = livePane,
           let autoLabel = binding.autoAssignedPaneLabel,
           !autoLabel.isEmpty,
           pane.label == autoLabel {
            _ = try? pane.setLabel("")
        }
        topicStore.persistBindings(immediate: true)
        if !rootOwnedByAnotherLivePane && patchCards {
            await patchExitedCards(
                for: binding,
                buffer: removedBuffer,
                livePane: livePane,
                prefetchedExitText: prefetchedExitText
            )
        }
        return true
    }

    func refreshBoundTopicCardsForControlToggle() async {
        let prefs = env.preferences()
        guard prefs.enabled, prefs.isConfigured, !env.serverStreamsTopics() else { return }
        for binding in Array(topicStore.boundTopics.values) {
            guard let (_, pane) = locatePane(binding.paneID),
                  !pane.isClosed,
                  pane.exited == nil,
                  paneHostsAgent(pane) else { continue }
            await patchAllTopicRootCards(for: binding, activityState: binding.activityState)
        }
    }

    func refreshBoundTopicsForOutputDisplayToggle() async {
        let prefs = env.preferences()
        guard prefs.enabled, prefs.isConfigured, !env.serverStreamsTopics() else { return }
        for binding in Array(topicStore.boundTopics.values) {
            guard let (model, pane) = locatePane(binding.paneID),
                  !pane.isClosed,
                  pane.exited == nil,
                  paneHostsAgent(pane) else { continue }
            topicStore.paneStates[pane.id]?.lastSyncedSnapshot = nil
            _ = try? await syncPaneInternal(
                pane: pane,
                in: model,
                force: true,
                allowCreateTopic: false
            )
        }
    }

    // MARK: - Prompt Echo / Shell Launch Hygiene

    nonisolated static func isEchoedPromptOnly(deltaLines: [String], pendingPrompt: String?) -> Bool {
        guard let pendingPrompt else { return false }
        let trimmedPrompt = pendingPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty else { return false }

        if trimmedPrompt.hasPrefix("⇄ ") {
            var sawRelayHeader = false
            var sawBlankAfterRelayHeader = false
            for rawLine in deltaLines {
                let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty {
                    if sawRelayHeader { sawBlankAfterRelayHeader = true }
                    continue
                }
                if FeishuTerminalOutputSegmenter.isHorizontalBorderLine(trimmed) {
                    continue
                }
                var candidate = trimmed
                for ch in ["│", "┃", "|"] {
                    if candidate.hasPrefix(ch) {
                        candidate = String(candidate.dropFirst()).trimmingCharacters(in: .whitespaces)
                    }
                    if candidate.hasSuffix(ch) {
                        candidate = String(candidate.dropLast()).trimmingCharacters(in: .whitespaces)
                    }
                }
                if candidate.hasPrefix("> ") || candidate.hasPrefix("❯ ") || candidate.hasPrefix("› ") {
                    candidate = String(candidate.dropFirst()).trimmingCharacters(in: .whitespaces)
                }
                if candidate.isEmpty { continue }
                if !sawRelayHeader {
                    if candidate.hasPrefix("[Fugue Agent Relay from ") {
                        sawRelayHeader = true
                        continue
                    }
                    return false
                }
                if sawBlankAfterRelayHeader {
                    return false
                }
                if candidate.hasPrefix("⏺")
                    || candidate.hasPrefix("●")
                    || candidate.hasPrefix("• ")
                    || candidate.hasPrefix("⚙")
                    || candidate.hasPrefix("🔧")
                    || candidate.hasPrefix("→ ") {
                    return false
                }
            }
            return sawRelayHeader
        }

        let expectedPromptLines = trimmedPrompt
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !expectedPromptLines.isEmpty else { return false }

        var matchedCount = 0
        for rawLine in deltaLines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            if FeishuTerminalOutputSegmenter.isHorizontalBorderLine(trimmed) {
                continue
            }
            var candidate = trimmed
            for ch in ["│", "┃", "|"] {
                if candidate.hasPrefix(ch) {
                    candidate = String(candidate.dropFirst()).trimmingCharacters(in: .whitespaces)
                }
                if candidate.hasSuffix(ch) {
                    candidate = String(candidate.dropLast()).trimmingCharacters(in: .whitespaces)
                }
            }
            if candidate.hasPrefix("> ") || candidate.hasPrefix("❯ ") || candidate.hasPrefix("› ") {
                candidate = String(candidate.dropFirst()).trimmingCharacters(in: .whitespaces)
            }
            if candidate.isEmpty { continue }
            if matchedCount < expectedPromptLines.count && candidate == expectedPromptLines[matchedCount] {
                matchedCount += 1
                continue
            }
            return false
        }
        return matchedCount > 0
    }

    nonisolated static func stripLeadingShellLaunchEcho(from lines: [String], launchCommand: String?) -> [String] {
        guard let launchCommand, !launchCommand.isEmpty, !lines.isEmpty else { return lines }
        var idx = 0
        var strippedEcho = false
        while idx < lines.count {
            let trimmed = lines[idx].trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                idx += 1
                continue
            }
            if !strippedEcho {
                if trimmed.contains(launchCommand) {
                    strippedEcho = true
                    idx += 1
                    continue
                }
                if launchCommand.count > 24 && idx + 1 < lines.count {
                    let maxEnd = min(idx + 3, lines.count - 1)
                    var joined = trimmed
                    var matchedEnd: Int?
                    for endIdx in (idx + 1)...maxEnd {
                        joined += lines[endIdx].trimmingCharacters(in: .whitespaces)
                        if joined.contains(launchCommand) {
                            matchedEnd = endIdx
                            break
                        }
                    }
                    if let matchedEnd {
                        strippedEcho = true
                        idx = matchedEnd + 1
                        continue
                    }
                }
            }
            break
        }
        guard strippedEcho else { return lines }
        while idx < lines.count && lines[idx].trimmingCharacters(in: .whitespaces).isEmpty {
            idx += 1
        }
        return idx < lines.count ? Array(lines[idx...]) : []
    }

    /// Returns `true` when `lines[..<cut]` has an even number of Markdown fence markers (` ``` ` or `~~~`),
    /// so advancing `baselineLines` to `cut` will not leave the next segment starting mid-code-block.
    nonisolated static func hasBalancedCodeFences(in lines: [String], before cut: Int) -> Bool {
        let end = min(max(0, cut), lines.count)
        var inFence = false
        for i in 0..<end {
            let trimmed = lines[i].trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                inFence.toggle()
            }
        }
        return !inFence
    }

    // MARK: - Multi-Segment Terminal Window Sync (`postCard` Root + `replyCardInThread` Segments + `patchCard`)

    @discardableResult
    func syncPaneInternal(
        pane: TerminalPane,
        in model: WorkspaceModel,
        force: Bool,
        allowCreateTopic: Bool
    ) async throws -> FeishuTopicBinding? {
        guard !topicStore.inFlightPanes.contains(pane.id) else { return topicStore.binding(for: pane.id) }
        guard paneHostsAgent(pane) else { return topicStore.binding(for: pane.id) }
        // While card sends for this pane fail, output and the watchdog wait for the backoff; a
        // forced sync, which a person or an inbound message asked for, tries at once.
        if !force, let retryAt = topicStore.paneStates[pane.id]?.sendFailure?.retryAt, Date() < retryAt {
            return topicStore.binding(for: pane.id)
        }
        topicStore.lockPane(pane.id)
        defer {
            topicStore.unlockPane(pane.id)
        }

        let now = Date()
        if let settleUntil = topicStore.paneStates[pane.id]?.resumeSettleUntil, now >= settleUntil {
            topicStore.paneStates[pane.id]?.resumeSettleUntil = nil
        }

        let prefs = env.preferences()
        let existingSnapshot = topicStore.binding(for: pane.id)
        let agentName = Self.resolveAgentDisplayName(for: pane, preserving: existingSnapshot?.agentName)
        let tab = model.tabs.first { $0.paneIDs.contains(pane.id) }
        let tabTitle = tab?.label ?? (pane.title.isEmpty ? model.workspaceName : pane.title)
        let workspaceName = model.workspaceName
        let displayPath = pane.displayPath.isEmpty ? pane.cwd : pane.displayPath
        let blockID = "block:" + pane.id.uuidString.lowercased()
        let allowInbound = prefs.allowInboundControl
        let oscState = Self.resolveActivityStatus(from: pane)

        let initialTrackAFile = Self.liveTrackAFileState(for: topicStore.paneStates[pane.id])
        let currentRevision = FeishuSyncedPaneRevision(
            generation: pane.terminalGeneration,
            title: pane.title,
            customLabel: pane.label,
            tabTitle: tabTitle,
            cwd: pane.cwd,
            programName: pane.programName,
            foregroundGroup: pane.foregroundGroup,
            oscActivityState: oscState,
            isClosed: pane.isClosed,
            trackAFilePath: initialTrackAFile?.path,
            trackAFileStamp: initialTrackAFile?.stamp
        )

        let paneProgramName = Self.resolvedAgentProgramName(for: pane, existingAgentName: existingSnapshot?.agentName)
        let isCodexPaneForAsk = (existingSnapshot != nil || allowCreateTopic)
            && prefs.allowInboundControl
            && (CodingAgent.detect(programName: paneProgramName) == .codex
                || CodingAgent.detect(text: existingSnapshot?.agentName ?? "") == .codex)
        let codexQuestionAwaitingRollout: Bool = {
            guard isCodexPaneForAsk else { return false }
            let isQuestionBlocked = oscState == .blocked
                || pane.statuses.values.contains(where: { $0.state == 3 || $0.kind == 2 })
            guard isQuestionBlocked else { return false }
            if let lastProbe = topicStore.paneStates[pane.id]?.lastSessionKeyProbeAt {
                return now.timeIntervalSince(lastProbe) >= 1.5
            }
            return true
        }()

        let hasRecentDesktopInteraction = hasRecentDesktopInteractionNeedingProbe(for: pane, now: now)

        if terminalCaptureProvider == nil,
           transcriptExtractorProvider == nil,
           sessionIdentityProvider == nil,
           trackAStreamLinesProvider == nil,
           !force,
           !codexQuestionAwaitingRollout,
           !hasRecentDesktopInteraction,
           (topicStore.paneStates[pane.id]?.pendingUnsyncedDesktopCards.isEmpty ?? true),
           let existing = topicStore.binding(for: pane.id),
           existing.pendingTurnPrompt == nil,
           existing.pendingTurnSentAt == nil,
           existing.pendingCompletionNotifyOpenID == nil,
           topicStore.paneStates[pane.id]?.isAwaitingResumeSelection != true,
           topicStore.paneStates[pane.id]?.resumeSettleUntil == nil,
           topicStore.paneStates[pane.id]?.lastSyncedSnapshot == currentRevision {
            return existing
        }

        let turnStartedAt = existingSnapshot?.pendingTurnStartedAt ?? existingSnapshot?.pendingTurnSentAt
        let panePID = pane.controlMetrics.pid
        let paneForegroundGroup = pane.foregroundGroup

        let shouldProbeSessionKey: Bool = {
            if force || hasRecentDesktopInteraction || existingSnapshot == nil || topicStore.paneStates[pane.id]?.activeAgentSessionKey == nil {
                return true
            }
            if topicStore.paneStates[pane.id]?.isAwaitingResumeSelection == true || topicStore.paneStates[pane.id]?.resumeSettleUntil != nil {
                return true
            }
            if let lastProbe = topicStore.paneStates[pane.id]?.lastSessionKeyProbeAt {
                return now.timeIntervalSince(lastProbe) >= 1.5
            }
            return true
        }()

        let rawActivityLines: [String]
        let cleanLines: [String]
        let activeTranscript: FeishuTrackATranscript?
        let probedSessionKey: String?
        let trackAModifiedAt: Date?
        let syncedTrackAFilePath: String?
        let syncedTrackAFileStamp: AgentTranscriptFileStamp?
        let trackAReadFailed: Bool
        var sameSessionClearedCutForSync: Int? = nil
        var didLiftClearedSuppressionWithContent = false
        var precomputedClassification: (deltaLines: [String], displayOptions: FeishuOutputDisplayOptions, segments: [FeishuClassifiedSegment])? = nil
        var precomputedScreenActivityState: FeishuAgentActivityState? = nil
        let initialDisplayOptions = prefs.outputDisplayOptions

        if terminalCaptureProvider == nil {
            let viewportSnapshot = self.viewportSnapshot(for: pane)
            let trackACaptureRows = max(120, (viewportSnapshot?.viewportLines.count ?? 40) * 2 + 60)
            let hasStickyTrackA = trackAStreamLinesProvider == nil
                && topicStore.paneStates[pane.id]?.lastTrackAStream?.foregroundGroup == pane.foregroundGroup
            let rawCapture = pane.captureTail(maxRows: hasStickyTrackA ? trackACaptureRows : Self.defaultTailCaptureRows)
            // The transcript is always read: the card footer shows its usage and reply time.
            let extractTranscriptWithExtractor = transcriptExtractorProvider == nil
            let probeSessionOnDisk = shouldProbeSessionKey && sessionIdentityProvider == nil
            let customTranscriptCandidate = transcriptExtractorProvider?(pane)
            let customSessionKey = shouldProbeSessionKey ? sessionIdentityProvider?(pane) : nil
            let cachedLocation: AgentSessionLocation? = {
                guard !shouldProbeSessionKey,
                      let cached = topicStore.paneStates[pane.id]?.lastSessionLocation,
                      cached.programName == paneProgramName,
                      cached.pid == panePID,
                      cached.foregroundGroup == paneForegroundGroup else {
                    return nil
                }
                return cached.location
            }()
            let isSettlingOrAwaitingSwitch = topicStore.paneStates[pane.id]?.isAwaitingResumeSelection == true
                || topicStore.paneStates[pane.id]?.resumeSettleUntil != nil
                || topicStore.paneStates[pane.id]?.clearedSessionSuppression != nil
                || hasRecentDesktopInteraction
            let allowCachedProbe = !force && !isSettlingOrAwaitingSwitch
            let clearedSuppressionSnapshot = topicStore.paneStates[pane.id]?.clearedSessionSuppression
            let probeCache = self.sessionLocationProbeCache
            let existingBufferSnapshot = topicStore.paneStates[pane.id]?.streamBuffer
            let existingLastTrackASnapshot = topicStore.paneStates[pane.id]?.lastTrackAStream
            let awaitingRevivedTrackABaselineSnapshot = topicStore.paneStates[pane.id]?.awaitingRevivedTrackABaseline == true
            let existingPendingPrompt = existingSnapshot?.pendingTurnPrompt
            let existingLaunchCommand = existingSnapshot?.turnLaunchCommand
            let hasCustomTrackAProvider = trackAStreamLinesProvider != nil
            let precomputedOscIdle = (oscState == .idle)

            let offMainResult = await Task.detached(priority: .utility) { () -> (
                rawActivityLines: [String],
                cleanLines: [String],
                promptLinesForTrackA: [String]?,
                trackALocation: AgentSessionLocation?,
                trackALines: [String]?,
                trackAModifiedAt: Date?,
                trackAFileStamp: AgentTranscriptFileStamp?,
                transcript: FeishuTrackATranscript?,
                sessionKey: String?,
                classified: (deltaLines: [String], displayOptions: FeishuOutputDisplayOptions, segments: [FeishuClassifiedSegment])?,
                screenActivityState: FeishuAgentActivityState?,
                clearedSuppressionDecision: FeishuClearedSessionDecision?,
                liveSessionKeyWithoutTranscript: String?
            ) in
                autoreleasepool {
                var record: (location: AgentSessionLocation, reading: AgentTranscriptReading)?
                if let cachedLocation,
                   FileManager.default.fileExists(atPath: cachedLocation.url.path),
                   let reading = AgentTranscriptTailReader.shared.read(
                       cachedLocation,
                       includeSummary: extractTranscriptWithExtractor,
                       includeThinking: initialDisplayOptions.showThinkingProcess
                   ) {
                    record = (cachedLocation, reading)
                } else {
                    if isSettlingOrAwaitingSwitch {
                        AgentRegistry.invalidateSessionLocationCaches(pid: panePID, foregroundGroup: paneForegroundGroup)
                    }
                    record = Self.readAgentTranscript(
                        programName: paneProgramName,
                        pid: panePID,
                        foregroundGroup: paneForegroundGroup,
                        includeSummary: extractTranscriptWithExtractor,
                        includeThinking: initialDisplayOptions.showThinkingProcess,
                        probeCache: probeCache,
                        allowCachedProbe: allowCachedProbe
                    )
                }

                var clearedSuppressionDecision: FeishuClearedSessionDecision? = nil
                if let suppression = clearedSuppressionSnapshot, let rec = record {
                    let decision = suppression.evaluate(
                        sessionKey: rec.location.identityKey,
                        transcriptPath: rec.location.url.path,
                        renderedLines: rec.reading.lines,
                        fileInode: rec.reading.fileInode,
                        committedOffset: rec.reading.committedOffset,
                        renderedTurnStartOffsets: rec.reading.renderedTurnStartOffsets,
                        renderedTurnStartLineIndices: rec.reading.renderedTurnStartLineIndices
                    )
                    clearedSuppressionDecision = decision
                    if decision.isSuppressed {
                        record = nil
                    }
                }

                let liveSessionKeyWithoutTranscript: String?
                if record == nil && clearedSuppressionSnapshot == nil && probeSessionOnDisk {
                    liveSessionKeyWithoutTranscript = AgentRegistry.activeSessionIdentityKey(
                        programName: paneProgramName,
                        pid: panePID,
                        foregroundGroup: paneForegroundGroup
                    )
                } else {
                    liveSessionKeyWithoutTranscript = nil
                }

                let rawTrackALines = record?.reading.lines
                let trackALines: [String]? = rawTrackALines.flatMap { lines in
                    (!lines.isEmpty || existingLastTrackASnapshot != nil) ? lines : nil
                }
                let clearedLiftCut: Int? = {
                    switch clearedSuppressionDecision {
                    case .liftSameSession(let cut):
                        return cut
                    case .liftNewSession:
                        return !(trackALines ?? []).isEmpty ? 0 : nil
                    case .suppress, .suppressAndReanchor, .none:
                        return nil
                    }
                }()
                let captureForExtraction = (!hasStickyTrackA && trackALines != nil)
                    ? Self.trailingRawLines(rawCapture, maxLines: trackACaptureRows)
                    : rawCapture
                let extracted = FeishuTerminalOutputSegmenter.extractCleanAndActivityTailLines(
                    from: captureForExtraction,
                    viewportSnapshot: viewportSnapshot,
                    maxActivityLines: 24
                )
                let screenActivity: FeishuAgentActivityState?
                if precomputedOscIdle {
                    let classifiedActivity = FeishuViewportExtractor.classifyActivity(from: extracted.rawActivityLines)
                    if classifiedActivity.hasInteractivePrompt {
                        screenActivity = .blocked
                    } else if classifiedActivity.isLikelyWorking {
                        screenActivity = .working
                    } else {
                        screenActivity = .idle
                    }
                } else {
                    screenActivity = nil
                }
                let resolvedTranscript: FeishuTrackATranscript? = extractTranscriptWithExtractor
                    ? Self.filterActiveTurnTranscript(
                        record.flatMap { record in record.reading.summary.map { ($0, record.reading.modifiedAt) } },
                        turnStartedAt: turnStartedAt
                    )
                    : nil
                let resolvedSessionKey: String? = probeSessionOnDisk ? record?.location.identityKey : nil

                // Compute live interactive prompts and speculative card classification inside the
                // same off-MainActor worker so `segmentClassifiedForFeishuCards` stays off `@MainActor`.
                let promptLines: [String]?
                let resolvedStreamLines: [String]
                if let trackALines {
                    let livePrompts = Self.liveInteractivePromptLines(in: extracted.cleanLines)
                    promptLines = livePrompts
                    resolvedStreamLines = Self.appendLiveInteractivePromptLines(livePrompts, to: trackALines)
                } else if let prev = existingLastTrackASnapshot,
                          hasCustomTrackAProvider || prev.foregroundGroup == paneForegroundGroup {
                    let livePrompts = Self.liveInteractivePromptLines(in: extracted.cleanLines)
                    promptLines = livePrompts
                    resolvedStreamLines = Self.appendLiveInteractivePromptLines(livePrompts, to: prev.lines)
                } else {
                    promptLines = nil
                    resolvedStreamLines = extracted.cleanLines
                }

                var speculativeClassified: (deltaLines: [String], displayOptions: FeishuOutputDisplayOptions, segments: [FeishuClassifiedSegment])? = nil
                if var specBuffer = existingBufferSnapshot {
                    let wasUsingTrackA = existingLastTrackASnapshot != nil
                    if let trackALines, !wasUsingTrackA {
                        if let cut = clearedLiftCut {
                            if cut > 0 && cut <= trackALines.count {
                                let prefix = Array(trackALines[..<cut])
                                if specBuffer.segmentCardIDs.isEmpty {
                                    specBuffer.rebaselineToCurrentHistory(cleanLines: prefix)
                                } else {
                                    specBuffer.rebaselinePrefixPreservingCards(prefix)
                                }
                            } else if specBuffer.segmentCardIDs.isEmpty {
                                specBuffer.rebaselineToCurrentHistory(cleanLines: [])
                            } else {
                                specBuffer.transitionInitialUnsealedCardToTrackA()
                            }
                        } else if !awaitingRevivedTrackABaselineSnapshot {
                            if FeishuTerminalOutputSegmenter.countTopLevelUserPrompts(in: trackALines) >= 2 {
                                if specBuffer.segmentCardIDs.isEmpty {
                                    specBuffer.rebaselineToCurrentHistory(cleanLines: trackALines)
                                } else if let lastPromptIdx = FeishuTerminalOutputSegmenter.lastTopLevelUserPromptIndex(in: trackALines),
                                          lastPromptIdx > 0 {
                                    specBuffer.rebaselinePrefixPreservingCards(Array(trackALines[..<lastPromptIdx]))
                                } else {
                                    specBuffer.transitionInitialUnsealedCardToTrackA()
                                }
                            } else {
                                specBuffer.transitionInitialUnsealedCardToTrackA()
                            }
                        }
                    }
                    let specRawDelta = specBuffer.ingest(cleanLines: resolvedStreamLines)
                    let specDelta = Self.stripLeadingShellLaunchEcho(
                        from: specRawDelta,
                        launchCommand: existingLaunchCommand
                    )
                    if !specDelta.isEmpty,
                       !Self.isEchoedPromptOnly(deltaLines: specDelta, pendingPrompt: existingPendingPrompt) {
                        let segments = FeishuOutputClassifier.segmentClassifiedForFeishuCards(
                            lines: specDelta,
                            displayOptions: initialDisplayOptions
                        )
                        speculativeClassified = (
                            deltaLines: specDelta,
                            displayOptions: initialDisplayOptions,
                            segments: segments
                        )
                    }
                }

                return (
                    extracted.rawActivityLines,
                    extracted.cleanLines,
                    promptLines,
                    record?.location,
                    trackALines,
                    record?.reading.modifiedAt,
                    record?.reading.fileStamp,
                    resolvedTranscript,
                    resolvedSessionKey,
                    speculativeClassified,
                    screenActivity,
                    clearedSuppressionDecision,
                    liveSessionKeyWithoutTranscript
                )
                }
            }.value

            guard !pane.isClosed, topicStore.binding(for: pane.id)?.rootMessageID == existingSnapshot?.rootMessageID else {
                return topicStore.binding(for: pane.id)
            }
            let sameSessionClearedCut: Int?
            switch offMainResult.clearedSuppressionDecision {
            case .liftNewSession:
                // Only lift `clearedSessionSuppression` and exit `resumeSettleUntil` once the new
                // session has renderable Track A content; if the new transcript file is initially
                // empty, keep the barrier armed so the first real turn arriving within 2.5s still
                // triggers `.liftNewSession` and clears settle instead of being swallowed.
                if !(offMainResult.trackALines ?? []).isEmpty {
                    topicStore.paneStates[pane.id]?.clearedSessionSuppression = nil
                    topicStore.paneStates[pane.id]?.resumeSettleUntil = nil
                    didLiftClearedSuppressionWithContent = true
                    sameSessionClearedCut = 0
                } else {
                    sameSessionClearedCut = nil
                }
            case .liftSameSession(let cut):
                topicStore.paneStates[pane.id]?.clearedSessionSuppression = nil
                topicStore.paneStates[pane.id]?.resumeSettleUntil = nil
                if let liftedKey = offMainResult.trackALocation?.identityKey ?? offMainResult.sessionKey {
                    removeSessionKeyFromRecentlyCleared(liftedKey, paneID: pane.id)
                }
                didLiftClearedSuppressionWithContent = true
                sameSessionClearedCut = cut
            case .suppressAndReanchor(let newInode, let newOffset):
                topicStore.paneStates[pane.id]?.clearedSessionSuppression?.baselineFileInode = newInode
                topicStore.paneStates[pane.id]?.clearedSessionSuppression?.baselineCommittedOffset = newOffset
                sameSessionClearedCut = nil
            case .suppress, .none:
                sameSessionClearedCut = nil
            }
            sameSessionClearedCutForSync = sameSessionClearedCut
            if let loc = offMainResult.trackALocation {
                pane.recordObservedLiveSession(
                    agent: loc.agent,
                    sessionID: loc.sessionID,
                    processGroupKey: TerminalPane.foregroundProcessGroupKey(
                        pid: panePID,
                        foregroundGroup: paneForegroundGroup
                    )
                )
                topicStore.recordTrackedTranscriptLocation(
                    loc,
                    paneID: pane.id,
                    programName: paneProgramName,
                    pid: panePID,
                    foregroundGroup: paneForegroundGroup
                )
            }
            let resolvedRawActivityLines: [String]
            let resolvedScreenCleanLines: [String]
            let precomputedPromptLines: [String]?
            if hasStickyTrackA,
               offMainResult.trackALines == nil,
               topicStore.paneStates[pane.id]?.lastTrackAStream?.foregroundGroup != pane.foregroundGroup {
                let fullRawCapture = pane.captureTail(maxRows: Self.defaultTailCaptureRows)
                let fullViewportSnapshot = self.viewportSnapshot(for: pane)
                let fullExtracted = await Task.detached(priority: .utility) {
                    let extracted = FeishuTerminalOutputSegmenter.extractCleanAndActivityTailLines(
                        from: fullRawCapture,
                        viewportSnapshot: fullViewportSnapshot,
                        maxActivityLines: 24
                    )
                    let screenActivity: FeishuAgentActivityState?
                    if precomputedOscIdle {
                        let classifiedActivity = FeishuViewportExtractor.classifyActivity(from: extracted.rawActivityLines)
                        screenActivity = classifiedActivity.hasInteractivePrompt ? .blocked : (classifiedActivity.isLikelyWorking ? .working : .idle)
                    } else {
                        screenActivity = nil
                    }
                    return (extracted.rawActivityLines, extracted.cleanLines, screenActivity)
                }.value
                guard !pane.isClosed, topicStore.binding(for: pane.id)?.rootMessageID == existingSnapshot?.rootMessageID else {
                    return topicStore.binding(for: pane.id)
                }
                resolvedRawActivityLines = fullExtracted.0
                resolvedScreenCleanLines = fullExtracted.1
                precomputedPromptLines = nil
                precomputedScreenActivityState = fullExtracted.2
            } else {
                resolvedRawActivityLines = offMainResult.rawActivityLines
                resolvedScreenCleanLines = offMainResult.cleanLines
                precomputedPromptLines = offMainResult.promptLinesForTrackA
                precomputedClassification = offMainResult.classified
                precomputedScreenActivityState = offMainResult.screenActivityState
            }
            // Detect desktop `/clear` / session switch before the new session creates its transcript file.
            var observedDesktopNewKey: String? = nil
            if offMainResult.trackALines == nil,
               let liveKey = offMainResult.liveSessionKeyWithoutTranscript,
               !liveKey.isEmpty,
               let prevKey = topicStore.paneStates[pane.id]?.activeAgentSessionKey ?? existingSnapshot?.agentSessionKey,
               liveKey != prevKey {
                resetPaneStateForObservedSessionSwitch(
                    paneID: pane.id,
                    previousSessionKey: prevKey,
                    newSessionKey: liveKey,
                    screenCleanLines: resolvedScreenCleanLines,
                    now: now
                )
                precomputedClassification = nil
                observedDesktopNewKey = liveKey
            }
            rawActivityLines = resolvedRawActivityLines
            cleanLines = resolveStreamLines(
                for: pane,
                screenCleanLines: resolvedScreenCleanLines,
                trackALines: offMainResult.trackALines,
                precomputedPromptLines: precomputedPromptLines,
                sameSessionClearedPrefixCut: sameSessionClearedCut
            )
            let suppressedCustomKey = customSessionKey.flatMap { key -> String? in
                if let suppression = topicStore.paneStates[pane.id]?.clearedSessionSuppression {
                    if suppression.suppresses(sessionKey: key) {
                        return nil
                    }
                    if !key.isEmpty && !(offMainResult.trackALines ?? []).isEmpty {
                        topicStore.paneStates[pane.id]?.clearedSessionSuppression = nil
                        topicStore.paneStates[pane.id]?.resumeSettleUntil = nil
                        didLiftClearedSuppressionWithContent = true
                    }
                }
                return key
            }
            let isCustomTranscriptSuppressed = (customSessionKey != nil && suppressedCustomKey == nil)
            if let customTranscriptCandidate, !isCustomTranscriptSuppressed {
                activeTranscript = Self.filterActiveTurnTranscript(customTranscriptCandidate, turnStartedAt: turnStartedAt)
            } else {
                activeTranscript = offMainResult.transcript
            }
            probedSessionKey = suppressedCustomKey ?? offMainResult.sessionKey ?? observedDesktopNewKey
            trackAModifiedAt = offMainResult.trackAModifiedAt
            if let loc = offMainResult.trackALocation {
                syncedTrackAFilePath = loc.url.path
                syncedTrackAFileStamp = offMainResult.trackAFileStamp
                trackAReadFailed = false
            } else {
                // If a tracked Track A file existed on disk and was not intentionally suppressed by
                // `/clear`, a `nil` read means the transcript read failed transiently; do not stamp
                // the pre-checked disk stat as synced or future ticks would skip the unread update.
                let wasSuppressed = offMainResult.clearedSuppressionDecision?.isSuppressed == true
                trackAReadFailed = !wasSuppressed && currentRevision.trackAFilePath != nil
                syncedTrackAFilePath = currentRevision.trackAFilePath
                syncedTrackAFileStamp = currentRevision.trackAFileStamp
            }
        } else {
            let raw = captureTerminalText(from: pane)
            let extractedScreen = FeishuTerminalOutputSegmenter.extractCleanAndActivityTailLines(
                from: raw,
                viewportSnapshot: nil,
                maxActivityLines: 24
            )
            let rawTrackALines = trackAStreamLinesProvider?(pane)
            let rawProbedSessionKey = sessionIdentityProvider?(pane)

            let effectiveTrackALines: [String]?
            let isSuppressedClearedSession: Bool
            var sameSessionClearedCut: Int? = nil
            if let suppression = topicStore.paneStates[pane.id]?.clearedSessionSuppression {
                if let rawProbedSessionKey, !rawProbedSessionKey.isEmpty {
                    switch suppression.evaluate(sessionKey: rawProbedSessionKey, renderedLines: rawTrackALines ?? []) {
                    case .suppress:
                        effectiveTrackALines = nil
                        isSuppressedClearedSession = true
                    case .suppressAndReanchor(let newInode, let newOffset):
                        topicStore.paneStates[pane.id]?.clearedSessionSuppression?.baselineFileInode = newInode
                        topicStore.paneStates[pane.id]?.clearedSessionSuppression?.baselineCommittedOffset = newOffset
                        effectiveTrackALines = nil
                        isSuppressedClearedSession = true
                    case .liftNewSession:
                        if !(rawTrackALines ?? []).isEmpty {
                            topicStore.paneStates[pane.id]?.clearedSessionSuppression = nil
                            topicStore.paneStates[pane.id]?.resumeSettleUntil = nil
                            didLiftClearedSuppressionWithContent = true
                            sameSessionClearedCut = 0
                        }
                        effectiveTrackALines = rawTrackALines
                        isSuppressedClearedSession = false
                    case .liftSameSession(let cut):
                        topicStore.paneStates[pane.id]?.clearedSessionSuppression = nil
                        topicStore.paneStates[pane.id]?.resumeSettleUntil = nil
                        removeSessionKeyFromRecentlyCleared(rawProbedSessionKey, paneID: pane.id)
                        didLiftClearedSuppressionWithContent = true
                        sameSessionClearedCut = cut
                        effectiveTrackALines = rawTrackALines
                        isSuppressedClearedSession = false
                    }
                } else {
                    effectiveTrackALines = rawTrackALines
                    isSuppressedClearedSession = false
                }
            } else {
                if rawTrackALines == nil,
                   let liveKey = rawProbedSessionKey,
                   !liveKey.isEmpty,
                   let prevKey = topicStore.paneStates[pane.id]?.activeAgentSessionKey ?? existingSnapshot?.agentSessionKey,
                   liveKey != prevKey {
                    resetPaneStateForObservedSessionSwitch(
                        paneID: pane.id,
                        previousSessionKey: prevKey,
                        newSessionKey: liveKey,
                        screenCleanLines: extractedScreen.cleanLines,
                        now: now
                    )
                }
                effectiveTrackALines = rawTrackALines
                isSuppressedClearedSession = false
            }
            sameSessionClearedCutForSync = sameSessionClearedCut

            rawActivityLines = extractedScreen.rawActivityLines
            cleanLines = resolveStreamLines(
                for: pane,
                screenCleanLines: extractedScreen.cleanLines,
                trackALines: effectiveTrackALines,
                sameSessionClearedPrefixCut: sameSessionClearedCut
            )
            // The record is always read (the card's usage and timing lines are always shown).
            activeTranscript = isSuppressedClearedSession
                ? nil
                : extractActiveTurnTranscript(for: pane, turnStartedAt: turnStartedAt)
            probedSessionKey = (shouldProbeSessionKey && !isSuppressedClearedSession) ? rawProbedSessionKey : nil
            trackAModifiedAt = nil
            syncedTrackAFilePath = currentRevision.trackAFilePath
            syncedTrackAFileStamp = currentRevision.trackAFileStamp
            trackAReadFailed = false
        }

        let syncedRevision = FeishuSyncedPaneRevision(
            generation: currentRevision.generation,
            title: currentRevision.title,
            customLabel: currentRevision.customLabel,
            tabTitle: currentRevision.tabTitle,
            cwd: currentRevision.cwd,
            programName: currentRevision.programName,
            foregroundGroup: currentRevision.foregroundGroup,
            oscActivityState: currentRevision.oscActivityState,
            isClosed: currentRevision.isClosed,
            trackAFilePath: syncedTrackAFilePath,
            trackAFileStamp: syncedTrackAFileStamp
        )

        if shouldProbeSessionKey {
            topicStore.paneStates[pane.id, default: FeishuPaneState()].lastSessionKeyProbeAt = now
        }
        if hasRecentDesktopInteraction {
            topicStore.paneStates[pane.id, default: FeishuPaneState()].lastDesktopFDProbeAt = now
            topicStore.paneStates[pane.id, default: FeishuPaneState()].lastDesktopProbeInteractionAt = pane.lastDesktopInteractionAt
        }
        if let usage = activeTranscript?.usage {
            topicStore.paneStates[pane.id, default: FeishuPaneState()].latestUsage = usage
        }
        if let activeBinding = topicStore.binding(for: pane.id),
           (CodingAgent.detect(programName: paneProgramName) == .codex
            || CodingAgent.detect(text: activeBinding.agentName) == .codex) {
            let tab = model.tabs.first { $0.paneIDs.contains(pane.id) }
            let tabTitle = tab?.label ?? (pane.title.isEmpty ? model.workspaceName : pane.title)
            env.onCodexPendingUserInput(pane, activeBinding, activeTranscript?.pendingUserInput, model.workspaceName, tabTitle)
        }

        let currentPrefs = env.preferences()
        let botOpenID = env.botOpenID()
        let ownerOpenID = authPolicy.effectiveOwnerOpenID(preferences: currentPrefs)

        if var existing = topicStore.binding(for: pane.id) {
            // Discard any queued unsynced desktop cards from a previous session BEFORE attempting
            // to drain them if the pane has already switched directly to a new session on desktop.
            if let sessionKey = probedSessionKey,
               let prevKey = topicStore.paneStates[pane.id]?.activeAgentSessionKey,
               prevKey != sessionKey {
                topicStore.paneStates[pane.id]?.pendingUnsyncedDesktopCards.removeAll()
            }
            // Drain any unsynced desktop turn cards whose pre-turn flush failed when a Feishu
            // prompt arrived first, posting them to their original target binding/root without
            // touching the active Feishu turn's working card. Never drain while a `/clear`
            // suppression barrier is active.
            if topicStore.paneStates[pane.id]?.clearedSessionSuppression == nil,
               let queuedItems = topicStore.paneStates[pane.id]?.pendingUnsyncedDesktopCards,
               !queuedItems.isEmpty {
                var remainingItems = queuedItems
                var drainedAny = false
                while let nextItem = remainingItems.first {
                    if let sentID = await sendSessionCardWithRetry(for: nextItem.targetBinding, cardData: nextItem.cardData) {
                        remainingItems.removeFirst()
                        existing.appendHistoricalCardID(sentID)
                        drainedAny = true
                    } else {
                        break
                    }
                }
                guard !pane.isClosed, topicStore.binding(for: pane.id)?.rootMessageID == existing.rootMessageID else {
                    return topicStore.binding(for: pane.id)
                }
                // Only write back remaining items if the queue wasn't cleared by a concurrent `/clear`.
                if topicStore.paneStates[pane.id]?.clearedSessionSuppression == nil {
                    topicStore.paneStates[pane.id, default: FeishuPaneState()].pendingUnsyncedDesktopCards = remainingItems
                }
                if drainedAny {
                    topicStore.setBinding(existing, for: pane.id)
                }
            }
            var didUpdateTurnTracking = false
            if existing.hasObservedForegroundAgent != true, Self.isAgentRunningInForeground(pane) {
                existing.hasObservedForegroundAgent = true
                didUpdateTurnTracking = true
            }
            let liveOscState = Self.resolveActivityStatus(from: pane)
            let intrinsicState: FeishuAgentActivityState
            if liveOscState != .idle {
                intrinsicState = liveOscState
            } else if let precomputedScreenActivityState {
                intrinsicState = precomputedScreenActivityState
            } else {
                intrinsicState = Self.resolveEffectiveActivityState(
                    from: pane,
                    activityLines: rawActivityLines,
                    pendingTurnSentAt: nil
                )
            }
            if oscState == .working {
                topicStore.paneStates[pane.id, default: FeishuPaneState()].observedOSCWorking = true
            }
            var effectiveState: FeishuAgentActivityState
            let liveCursorQuestion: CursorPendingQuestion? = pane.exited == nil
                ? AgentInteractiveQuestionParser.parseScreen(
                    rawActivityLines.joined(separator: "\n"),
                    agentHint: CodingAgent.detect(programName: pane.programName)
                )
                : nil
            if liveCursorQuestion != nil {
                effectiveState = .blocked
            } else if intrinsicState == .idle,
               let sentAt = existing.pendingTurnSentAt,
               Date().timeIntervalSince(sentAt) < pendingTurnBridgeWindow {
                effectiveState = .working
            } else {
                effectiveState = intrinsicState
            }

            var sessionSwitched = false
            let previousSessionObservedAt = topicStore.paneStates[pane.id]?.lastSessionObservedAt
            if let sessionKey = probedSessionKey {
                if let prevKey = topicStore.paneStates[pane.id]?.activeAgentSessionKey, prevKey != sessionKey {
                    sessionSwitched = true
                    topicStore.paneStates[pane.id]?.lastCompletedTurnElapsedSeconds = nil
                    topicStore.paneStates[pane.id]?.hookTurnEndedAt = nil
                    topicStore.paneStates[pane.id]?.didSplitAfterProactiveSendInCurrentTurn = false
                    topicStore.paneStates[pane.id]?.lastCompletedTailCardID = nil
                    topicStore.paneStates[pane.id]?.pendingUnsyncedDesktopCards.removeAll()
                    if activeTranscript?.usage == nil {
                        topicStore.paneStates[pane.id]?.latestUsage = nil
                    }
                }
                topicStore.paneStates[pane.id, default: FeishuPaneState()].activeAgentSessionKey = sessionKey
                topicStore.paneStates[pane.id, default: FeishuPaneState()].lastSessionObservedAt = now
                if existing.agentSessionKey != sessionKey {
                    existing.agentSessionKey = sessionKey
                    didUpdateTurnTracking = true
                }
            }

            var buffer: FeishuTerminalStreamBuffer
            let hadExistingBuffer: Bool
            if let existingBuffer = topicStore.paneStates[pane.id]?.streamBuffer {
                buffer = existingBuffer
                hadExistingBuffer = true
            } else {
                var restored = FeishuTerminalStreamBuffer()
                let initialCard = existing.streamingMessageID != existing.rootMessageID && !existing.streamingMessageID.isEmpty
                    ? existing.streamingMessageID
                    : nil
                restored.initializeOnBind(
                    cleanLines: cleanLines,
                    initialCardID: initialCard,
                    suppressHistoricalReplay: Self.looksLikeResumedSessionOnBind(cleanLines: cleanLines, rawActivityLines: rawActivityLines)
                )
                topicStore.paneStates[pane.id, default: FeishuPaneState()].streamBuffer = restored
                buffer = restored
                hadExistingBuffer = false
            }
            let preIngestArchivedLines = buffer.archivedLines
            let preIngestScreenLines = buffer.lastScreenLines
            var rawDeltaLines = buffer.ingest(cleanLines: cleanLines)
            var suppressedResumeReplay = false

            let isRevivedSession = topicStore.paneStates[pane.id]?.revivedAt != nil
            let revivedAt = topicStore.paneStates[pane.id]?.revivedAt ?? .distantPast
            let userInteractedSinceRevive = pane.lastDesktopInteractionAt.map { $0 > revivedAt } ?? false
            let transcriptModifiedAfterRevive = trackAModifiedAt.map { $0 > revivedAt } ?? false

            let isFreshDesktopNewSingleTurn: Bool = {
                guard sessionSwitched,
                      existing.pendingTurnPrompt == nil,
                      topicStore.paneStates[pane.id]?.awaitingRevivedTrackABaseline != true,
                      topicStore.paneStates[pane.id]?.awaitingRevivedInitialContent != true,
                      topicStore.paneStates[pane.id]?.isAwaitingResumeSelection != true,
                      FeishuTerminalOutputSegmenter.countTopLevelUserPrompts(in: cleanLines) == 1,
                      let modAt = trackAModifiedAt else {
                    return false
                }
                let referenceTime = previousSessionObservedAt ?? existing.lastUpdatedAt
                let afterRevive = topicStore.paneStates[pane.id]?.revivedAt.map { modAt >= $0 } ?? true
                return afterRevive && modAt >= referenceTime && now.timeIntervalSince(modAt) <= 30.0
            }()
            if isFreshDesktopNewSingleTurn {
                buffer.rebaselineToCurrentHistory(cleanLines: [])
                rawDeltaLines = buffer.ingest(cleanLines: cleanLines)
                precomputedClassification = nil
            }

            if topicStore.paneStates[pane.id]?.pendingRevivedTrackATransition == true {
                topicStore.paneStates[pane.id]?.pendingRevivedTrackATransition = false
                topicStore.paneStates[pane.id]?.awaitingRevivedTrackABaseline = false
                topicStore.paneStates[pane.id]?.awaitingRevivedInitialContent = false
                let hasGenuinePostReviveTurn = existing.pendingTurnPrompt != nil
                    || existing.pendingTurnSentAt != nil
                    || ((oscState == .working || intrinsicState == .working)
                        && (transcriptModifiedAfterRevive || userInteractedSinceRevive))
                if hasGenuinePostReviveTurn {
                    if let lastPromptIdx = FeishuTerminalOutputSegmenter.lastTopLevelUserPromptIndex(in: cleanLines),
                       lastPromptIdx > 0 {
                        buffer.rebaselinePrefixPreservingCards(Array(cleanLines[..<lastPromptIdx]))
                    } else {
                        buffer.transitionInitialUnsealedCardToTrackA()
                    }
                    rawDeltaLines = buffer.ingest(cleanLines: cleanLines)
                } else {
                    buffer.rebaselineToCurrentHistory(cleanLines: cleanLines)
                    rawDeltaLines = []
                    suppressedResumeReplay = true
                }
            } else if FeishuTerminalOutputSegmenter.isInteractiveResumePickerScreen(cleanLines) {
                topicStore.paneStates[pane.id, default: FeishuPaneState()].isAwaitingResumeSelection = true
                buffer.rebaselineToCurrentHistory(cleanLines: cleanLines)
                rawDeltaLines = []
                suppressedResumeReplay = true
            } else if topicStore.paneStates[pane.id]?.isAwaitingResumeSelection == true {
                topicStore.paneStates[pane.id]?.isAwaitingResumeSelection = false
                topicStore.paneStates[pane.id, default: FeishuPaneState()].resumeSettleUntil = now.addingTimeInterval(2.5)
                buffer.rebaselineToCurrentHistory(cleanLines: cleanLines)
                rawDeltaLines = []
                suppressedResumeReplay = true
            } else if FeishuTerminalOutputSegmenter.containsSlashResumePrompt(in: rawDeltaLines) {
                topicStore.paneStates[pane.id, default: FeishuPaneState()].resumeSettleUntil = now.addingTimeInterval(2.5)
                buffer.rebaselineToCurrentHistory(cleanLines: cleanLines)
                rawDeltaLines = []
                suppressedResumeReplay = true
            } else if sessionSwitched,
                      !isFreshDesktopNewSingleTurn,
                      existing.pendingTurnPrompt == nil,
                      (FeishuTerminalOutputSegmenter.countTopLevelUserPrompts(in: cleanLines) >= 2
                          || buffer.didReplaceTopOriginWithoutScrollShift) {
                topicStore.paneStates[pane.id, default: FeishuPaneState()].resumeSettleUntil = now.addingTimeInterval(2.5)
                buffer.rebaselineToCurrentHistory(cleanLines: cleanLines)
                rawDeltaLines = []
                suppressedResumeReplay = true
            } else if let settleUntil = topicStore.paneStates[pane.id]?.resumeSettleUntil, now < settleUntil {
                let allowEarlyWorkingExit = !isRevivedSession
                    || existing.pendingTurnPrompt != nil
                    || existing.pendingTurnSentAt != nil
                    || userInteractedSinceRevive
                    || transcriptModifiedAfterRevive
                if allowEarlyWorkingExit
                    && (oscState == .working || intrinsicState == .working)
                    && !buffer.didReplaceTopOriginWithoutScrollShift
                    && FeishuTerminalOutputSegmenter.countTopLevelUserPrompts(in: rawDeltaLines) <= 1
                    && !rawDeltaLines.isEmpty {
                    topicStore.paneStates[pane.id]?.resumeSettleUntil = nil
                    topicStore.paneStates[pane.id]?.awaitingRevivedInitialContent = false
                } else {
                    buffer.rebaselineToCurrentHistory(cleanLines: cleanLines)
                    rawDeltaLines = []
                    suppressedResumeReplay = true
                }
            } else if existing.pendingTurnPrompt == nil,
                      sameSessionClearedCutForSync == nil,
                      !didLiftClearedSuppressionWithContent,
                      (buffer.didReplaceTopOriginWithoutScrollShift || buffer.segmentCardIDs.isEmpty),
                      FeishuTerminalOutputSegmenter.countTopLevelUserPrompts(in: rawDeltaLines) >= 2 {
                topicStore.paneStates[pane.id, default: FeishuPaneState()].resumeSettleUntil = now.addingTimeInterval(2.0)
                buffer.rebaselineToCurrentHistory(cleanLines: cleanLines)
                rawDeltaLines = []
                suppressedResumeReplay = true
            } else {
                if let settleUntil = topicStore.paneStates[pane.id]?.resumeSettleUntil, now >= settleUntil {
                    topicStore.paneStates[pane.id]?.resumeSettleUntil = nil
                }
                if existing.pendingTurnPrompt != nil
                    || existing.pendingTurnSentAt != nil
                    || userInteractedSinceRevive
                    || oscState == .working
                    || intrinsicState == .working {
                    topicStore.paneStates[pane.id]?.awaitingRevivedInitialContent = false
                } else if topicStore.paneStates[pane.id]?.awaitingRevivedInitialContent == true,
                          !rawDeltaLines.isEmpty,
                          (trackAModifiedAt == nil || !transcriptModifiedAfterRevive) {
                    buffer.rebaselineToCurrentHistory(cleanLines: cleanLines)
                    rawDeltaLines = []
                    suppressedResumeReplay = true
                    topicStore.paneStates[pane.id, default: FeishuPaneState()].resumeSettleUntil = now.addingTimeInterval(3.0)
                }
            }

            if suppressedResumeReplay {
                topicStore.paneStates[pane.id, default: FeishuPaneState()].lastObservedTurnText = ""
                if existing.pendingCompletionNotifyOpenID != nil {
                    consumeTurnCompletionMentionTracking(binding: &existing, paneID: pane.id)
                }
                didUpdateTurnTracking = true
            }

            var deltaLines = Self.stripLeadingShellLaunchEcho(
                from: rawDeltaLines,
                launchCommand: existing.turnLaunchCommand
            )
            let waitingForFirstAgentOutput = Self.isEchoedPromptOnly(
                deltaLines: deltaLines,
                pendingPrompt: existing.pendingTurnPrompt
            )
            // Single-pass classification off `@MainActor`: reuse speculative worker output when
            // `deltaLines` and `displayOptions` match, otherwise offload to `.utility` so MainActor never runs 15+ regex passes.
            let currentDisplayOptions = currentPrefs.outputDisplayOptions
            var classifiedSegments: [FeishuClassifiedSegment]
            if waitingForFirstAgentOutput || deltaLines.isEmpty {
                classifiedSegments = []
            } else if let precomputed = precomputedClassification,
                      precomputed.deltaLines == deltaLines,
                      precomputed.displayOptions == currentDisplayOptions {
                classifiedSegments = precomputed.segments
            } else {
                let linesToClassify = deltaLines
                let optionsToApply = currentDisplayOptions
                classifiedSegments = await Task.detached(priority: .utility) {
                    FeishuOutputClassifier.segmentClassifiedForFeishuCards(
                        lines: linesToClassify,
                        displayOptions: optionsToApply
                    )
                }.value
                guard !pane.isClosed, topicStore.binding(for: pane.id)?.rootMessageID == existing.rootMessageID else {
                    return topicStore.binding(for: pane.id)
                }
            }
            var slices = classifiedSegments.map(\.slice)
            var segments = classifiedSegments.map(\.text)

            let mentionID = authPolicy.resolvedMentionOpenID(
                preferred: existing.notifyOpenID,
                preferences: currentPrefs,
                botOpenID: botOpenID
            )
            if existing.notifyOpenID == nil, let mentionID {
                existing.notifyOpenID = mentionID
                didUpdateTurnTracking = true
            }

            var currentTurnTextSig = segments.joined(separator: "\u{1E}")
            let previousTurnTextSig = topicStore.paneStates[pane.id]?.lastObservedTurnText
            var didTurnTextChange: Bool
            if let previousTurnTextSig {
                didTurnTextChange = currentTurnTextSig != previousTurnTextSig
            } else {
                didTurnTextChange = !segments.isEmpty
            }

            // Autonomous post-completion continuation (e.g. Claude Code `<task-notification>` waking
            // the agent after a background command finishes): no user prompt was written, so Track A
            // appends the new turn directly onto the already-completed tail card's segment. When the
            // prior turn already completed (not `.working`/`.blocked`, no pending turn) and genuinely
            // new output arrives alongside an active working/streaming state or a fresh `Stop` hook,
            // keep the completed card untouched and start a fresh card for the continuation output.
            // Late JSONL flushes of an already-finished turn have neither working/streaming state nor
            // a new `Stop` hook, so they continue patching the completed card in place.
            let hasActiveAsk = env.hasActiveAsk(pane.id)
            if hadExistingBuffer,
               !suppressedResumeReplay,
               existing.pendingCompletionNotifyOpenID == nil,
               existing.pendingTurnPrompt == nil,
               existing.pendingTurnSentAt == nil,
               existing.activityState != .working,
               existing.activityState != .blocked,
               !hasActiveAsk,
               didTurnTextChange,
               !buffer.didReplaceTopOriginWithoutScrollShift,
               !buffer.didResetOnLastIngest,
               let tailCardID = buffer.segmentCardIDs.last,
               !buffer.sealedCardIDs.contains(tailCardID),
               classifiedSegments.count <= buffer.segmentCardIDs.count {
                let tailParsed = buffer.lastSentPayloadByCardID[tailCardID]
                    .flatMap(FeishuTopicStore.parseSegmentPayloadSignature)
                let tailMention = tailParsed?.mentionOpenID
                    ?? (tailCardID == existing.streamingMessageID ? existing.lastMentionOpenID : nil)
                let tailAlreadyCompleted = tailMention != nil
                    || topicStore.paneStates[pane.id]?.lastCompletedTailCardID == tailCardID
                let hasPendingStopHookNow = topicStore.paneStates[pane.id]?.hookTurnEndedAt != nil
                let isActiveContinuation: Bool = {
                    if hasPendingStopHookNow { return true }
                    if let activeTranscript {
                        return activeTranscript.turnState == .streaming
                    }
                    return liveOscState == .working || oscState == .working
                }()
                if tailAlreadyCompleted && isActiveContinuation {
                    let preIngestFullLines = preIngestArchivedLines + preIngestScreenLines
                    var candidateBuffer = buffer
                    candidateBuffer.rebaselineToCurrentHistory(cleanLines: preIngestFullLines)
                    let continuationRawDelta = candidateBuffer.ingest(cleanLines: cleanLines)
                    let continuationDelta = Self.stripLeadingShellLaunchEcho(
                        from: continuationRawDelta,
                        launchCommand: existing.turnLaunchCommand
                    )
                    if !continuationDelta.isEmpty {
                        let continuationClassified = FeishuOutputClassifier.segmentClassifiedForFeishuCards(
                            lines: continuationDelta,
                            displayOptions: currentDisplayOptions
                        )
                        if !continuationClassified.isEmpty {
                            buffer = candidateBuffer
                            rawDeltaLines = continuationRawDelta
                            deltaLines = continuationDelta
                            classifiedSegments = continuationClassified
                            slices = continuationClassified.map(\.slice)
                            segments = continuationClassified.map(\.text)
                            currentTurnTextSig = segments.joined(separator: "\u{1E}")
                            didTurnTextChange = true
                            topicStore.paneStates[pane.id]?.lastCompletedTailCardID = nil
                            topicStore.paneStates[pane.id]?.didSplitAfterProactiveSendInCurrentTurn = false
                            if existing.streamingMessageID == tailCardID {
                                existing.streamingMessageID = ""
                            }
                            didUpdateTurnTracking = true
                        }
                    }
                }
            }
            topicStore.paneStates[pane.id, default: FeishuPaneState()].lastObservedTurnText = currentTurnTextSig

            var pendingBridgeWindowExpired = false
            if !segments.isEmpty {
                if existing.pendingTurnPrompt != nil || existing.pendingTurnSentAt != nil {
                    existing.pendingTurnPrompt = nil
                    existing.pendingTurnSentAt = nil
                    didUpdateTurnTracking = true
                }
            } else if let sentAt = existing.pendingTurnSentAt,
                      now.timeIntervalSince(sentAt) >= pendingTurnBridgeWindow {
                existing.pendingTurnPrompt = nil
                existing.pendingTurnSentAt = nil
                pendingBridgeWindowExpired = true
                didUpdateTurnTracking = true
            }

            if didTurnTextChange && !segments.isEmpty {
                topicStore.paneStates[pane.id, default: FeishuPaneState()].hasObservedPostClearContentOutput = true
                topicStore.paneStates[pane.id, default: FeishuPaneState()].awaitingPostClearTurnOutput = false
            }
            if didTurnTextChange || intrinsicState == .working {
                topicStore.paneStates[pane.id, default: FeishuPaneState()].lastTurnOutputAt = now
                if existing.pendingCompletionNotifyOpenID != nil,
                   existing.hasObservedTurnWorkingOrOutput != true {
                    existing.hasObservedTurnWorkingOrOutput = true
                    didUpdateTurnTracking = true
                }
            }

            let priorPendingMention = existing.pendingCompletionNotifyOpenID
            let priorNotifyOpenID = existing.notifyOpenID

            if !suppressedResumeReplay, !pendingBridgeWindowExpired {
                let currentTailCardID = buffer.segmentCardIDs.last
                let previousTailParsed = currentTailCardID
                    .flatMap { buffer.lastSentPayloadByCardID[$0] }
                    .flatMap(FeishuTopicStore.parseSegmentPayloadSignature)
                let currentTailExistingMention = previousTailParsed?.mentionOpenID
                    ?? (currentTailCardID == existing.streamingMessageID ? existing.lastMentionOpenID : nil)
                let previousTailTextEmpty = (previousTailParsed?.terminalText ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .isEmpty
                let createsNewSegmentCard = classifiedSegments.count > buffer.segmentCardIDs.count
                let hasSubstantiveSegments = !classifiedSegments.isEmpty && !classifiedSegments.allSatisfy(\.isStartupBannerOnly)
                let tailStartsNewTurn = classifiedSegments.last?.startsWithUserPrompt ?? false
                let hasPendingStopHook = topicStore.paneStates[pane.id]?.hookTurnEndedAt != nil

                if existing.pendingCompletionNotifyOpenID == nil, existing.pendingTurnSentAt == nil {
                    // When a non-Ask `.blocked` prompt (such as a terminal approval dialog) already
                    // delivered a mention on the current tail card and the agent subsequently leaves
                    // `.blocked` to resume work or explicitly finish on that same card, re-arm
                    // completion tracking so the real turn end alerts. Never re-arm while still
                    // `.blocked` or solely from a prompt disappearing into `.idle`.
                    let resumedAfterBlocked = existing.activityState == .blocked
                        && !hasActiveAsk
                        && effectiveState != .blocked
                        && intrinsicState != .blocked
                        && liveOscState != .blocked
                        && hasSubstantiveSegments
                        && (
                            intrinsicState == .working
                            || liveOscState == .working
                            || oscState == .working
                            || liveOscState == .done
                            || oscState == .done
                            || hasPendingStopHook
                            || activeTranscript?.turnState == .streaming
                        )
                    let shouldArmLocalTurn = (createsNewSegmentCard && hasSubstantiveSegments)
                        || resumedAfterBlocked
                        || (currentTailExistingMention == nil && hasSubstantiveSegments && (
                            didTurnTextChange
                            || intrinsicState == .working
                            || oscState == .working
                            || oscState == .done
                            || oscState == .blocked
                            || oscState == .error
                            || hasPendingStopHook
                        ))
                        || (currentTailExistingMention == nil && segments.isEmpty && (intrinsicState == .working || oscState == .working))

                    if shouldArmLocalTurn {
                        let preferOwner = tailStartsNewTurn && (!previousTailTextEmpty || createsNewSegmentCard)
                        let preferredCandidate: String? = preferOwner
                            ? (ownerOpenID.isEmpty ? existing.notifyOpenID : ownerOpenID)
                            : (existing.notifyOpenID ?? (ownerOpenID.isEmpty ? nil : ownerOpenID))
                        if let target = authPolicy.resolvedMentionOpenID(preferred: preferredCandidate, preferences: currentPrefs, botOpenID: botOpenID) {
                            existing.pendingCompletionNotifyOpenID = target
                            existing.pendingCompletionIsLocalTurn = true
                            existing.pendingTurnStartedAt = topicStore.paneStates[pane.id]?.hookTurnEndedAt.map { min(now, $0) } ?? now
                            existing.hasObservedTurnWorkingOrOutput = true
                            if preferOwner {
                                existing.notifyOpenID = target
                            }
                            didUpdateTurnTracking = true
                        }
                    }
                } else if segments.count > 1,
                          createsNewSegmentCard,
                          tailStartsNewTurn,
                          existing.pendingTurnPrompt == nil,
                          existing.pendingTurnSentAt == nil {
                    let ownerCandidate = ownerOpenID.isEmpty ? existing.notifyOpenID : ownerOpenID
                    if let ownerTarget = authPolicy.resolvedMentionOpenID(preferred: ownerCandidate, preferences: currentPrefs, botOpenID: botOpenID) {
                        existing.pendingCompletionNotifyOpenID = ownerTarget
                        existing.pendingCompletionIsLocalTurn = true
                        existing.pendingTurnStartedAt = topicStore.paneStates[pane.id]?.hookTurnEndedAt.map { min(now, $0) } ?? now
                        existing.hasObservedTurnWorkingOrOutput = true
                        existing.notifyOpenID = ownerTarget
                        didUpdateTurnTracking = true
                    }
                }
            }

            var turnCompletedViaHook = false
            if existing.pendingCompletionNotifyOpenID != nil {
                if activeTranscript != nil, existing.hasObservedTurnWorkingOrOutput != true {
                    existing.hasObservedTurnWorkingOrOutput = true
                    didUpdateTurnTracking = true
                }

                let isLocalTurn = existing.pendingCompletionIsLocalTurn == true
                let turnStartedAt = existing.pendingTurnStartedAt ?? existing.pendingTurnSentAt ?? .distantPast
                let hookCompletedTurn: Bool
                if let hookEndedAt = topicStore.paneStates[pane.id]?.hookTurnEndedAt,
                   hookEndedAt >= turnStartedAt,
                   effectiveState != .blocked {
                    effectiveState = .idle
                    hookCompletedTurn = true
                    turnCompletedViaHook = true
                    if existing.hasObservedTurnWorkingOrOutput != true {
                        existing.hasObservedTurnWorkingOrOutput = true
                        didUpdateTurnTracking = true
                    }
                } else {
                    hookCompletedTurn = false
                    if oscState == .idle && effectiveState != .blocked {
                        if activeTranscript?.turnState == .streaming {
                            effectiveState = .working
                            topicStore.paneStates[pane.id, default: FeishuPaneState()].lastTurnOutputAt = now
                            let recheckDelay = max(1.0, min(idleCompletionSettleInterval, 2.0))
                            scheduleIdleCompletionSettleSync(for: pane.id, delay: recheckDelay)
                        } else if activeTranscript?.turnState == .completed,
                                  intrinsicState == .idle,
                                  !didTurnTextChange {
                            // Authoritative JSONL turn completion (`end_turn` / `turn_complete`) and output has settled.
                        } else if !isLocalTurn,
                                  topicStore.paneStates[pane.id]?.observedOSCWorking != true,
                                  idleCompletionSettleInterval > 0 {
                            if didTurnTextChange && !segments.isEmpty {
                topicStore.paneStates[pane.id, default: FeishuPaneState()].hasObservedPostClearContentOutput = true
                topicStore.paneStates[pane.id, default: FeishuPaneState()].awaitingPostClearTurnOutput = false
            }
            if didTurnTextChange || intrinsicState == .working {
                                if effectiveState == .idle {
                                    effectiveState = .working
                                }
                                scheduleIdleCompletionSettleSync(for: pane.id, delay: idleCompletionSettleInterval + 0.05)
                            } else if effectiveState == .idle, let lastOut = topicStore.paneStates[pane.id]?.lastTurnOutputAt {
                                let elapsed = now.timeIntervalSince(lastOut)
                                if elapsed < idleCompletionSettleInterval {
                                    effectiveState = .working
                                    scheduleIdleCompletionSettleSync(for: pane.id, delay: (idleCompletionSettleInterval - elapsed) + 0.05)
                                }
                            }
                        }
                    }
                }

                if isLocalTurn,
                   !hookCompletedTurn,
                   !hasActiveAsk,
                   effectiveState == .idle,
                   classifiedSegments.last?.isPromptOnly == true {
                    let elapsed = now.timeIntervalSince(turnStartedAt)
                    if elapsed < pendingTurnBridgeWindow {
                        effectiveState = .working
                        let recheckDelay = max(0.5, min(idleCompletionSettleInterval > 0 ? idleCompletionSettleInterval : 1.0, pendingTurnBridgeWindow - elapsed + 0.05))
                        scheduleIdleCompletionSettleSync(for: pane.id, delay: recheckDelay)
                    } else {
                        consumeTurnCompletionMentionTracking(binding: &existing, paneID: pane.id)
                        didUpdateTurnTracking = true
                    }
                }

                if pendingBridgeWindowExpired,
                   !hasActiveAsk,
                   existing.hasObservedTurnWorkingOrOutput != true,
                   effectiveState == .idle {
                    consumeTurnCompletionMentionTracking(binding: &existing, paneID: pane.id)
                    didUpdateTurnTracking = true
                }
            }

            if effectiveState == .working {
                topicStore.paneStates[pane.id]?.lastCompletedTurnElapsedSeconds = nil
            }
            let detectedAgentForTitle = CodingAgent.detect(programName: pane.programName)
                ?? CodingAgent.detect(text: agentName)
            if let liveSessionTitle = FeishuBridgeTopicSharing.resolveClearedSessionName(
                adapterTitle: nil,
                paneTitle: pane.title,
                tabLabel: tab?.label,
                bindingTabTitle: "",
                workspaceName: "",
                agentName: agentName,
                detectedAgent: detectedAgentForTitle
            ) {
                topicStore.paneStates[pane.id, default: FeishuPaneState()].lastKnownSessionTitle = liveSessionTitle
            }
            if !suppressedResumeReplay, (!segments.isEmpty || effectiveState == .working) {
                topicStore.paneStates[pane.id, default: FeishuPaneState()].hasObservedActivitySinceLastClear = true
            }

            let stateTransition = existing.activityState != effectiveState
            let rootMetaChanged = existing.workspaceName != workspaceName
                || existing.tabTitle != tabTitle
                || existing.agentName != agentName
                || existing.displayPath != displayPath
            if stateTransition || rootMetaChanged {
                var rootSnapshot = existing
                rootSnapshot.workspaceName = workspaceName
                rootSnapshot.tabTitle = tabTitle
                rootSnapshot.agentName = agentName
                rootSnapshot.displayPath = displayPath
                rootSnapshot.activityState = effectiveState
                await patchAllTopicRootCards(for: rootSnapshot, activityState: effectiveState)
                guard topicStore.binding(for: pane.id)?.rootMessageID == existing.rootMessageID else {
                    return topicStore.binding(for: pane.id)
                }
            }

            if segments.isEmpty {
                let completionMentionTarget = pendingTurnCompletionMentionOpenID(
                    for: existing,
                    effectiveState: effectiveState
                )
                topicStore.paneStates[pane.id, default: FeishuPaneState()].streamBuffer = buffer
                var didMutateEmptyBranch = false
                var didAddEmptyCard = false
                var didDeferEmptyTailPatch = false

                if let tailCardID = buffer.segmentCardIDs.last {
                    if !buffer.sealedCardIDs.contains(tailCardID) {
                        let segNumber = buffer.compactedSegmentCount + buffer.segmentCardIDs.count
                        let previousParsed = buffer.lastSentPayloadByCardID[tailCardID]
                            .flatMap { FeishuTopicStore.parseSegmentPayloadSignature($0) }
                        let existingCardMention = previousParsed?.mentionOpenID
                            ?? (tailCardID == existing.streamingMessageID ? existing.lastMentionOpenID : nil)
                        let preservedTerminalText: String = {
                            guard !suppressedResumeReplay,
                                  let prevText = previousParsed?.terminalText,
                                  !prevText.isEmpty else {
                                return ""
                            }
                            let filteredPrev = FeishuOutputClassifier.segmentClassifiedForFeishuCards(
                                lines: prevText.components(separatedBy: "\n"),
                                displayOptions: currentDisplayOptions
                            )
                            return filteredPrev.map(\.text).joined(separator: "\n\n")
                        }()
                        let cardMentionID = completionMentionTarget ?? existingCardMention
                        let isTurnCompleted = effectiveState != .working
                        let turnElapsed = resolvedTurnElapsedSeconds(
                            for: existing,
                            paneID: pane.id,
                            isTurnCompleted: isTurnCompleted,
                            now: now
                        )
                        let cardFooter = resolveCardFooter(
                            pane: pane,
                            workspaceName: workspaceName,
                            agentName: agentName,
                            sessionKey: existing.agentSessionKey ?? topicStore.paneStates[pane.id]?.activeAgentSessionKey,
                            isFinalTurnCard: true,
                            isTurnCompleted: isTurnCompleted,
                            elapsedSeconds: turnElapsed,
                            preferences: currentPrefs,
                            now: now
                        )
                        let sig = FeishuTopicStore.segmentPayloadSignature(
                            agentName: agentName,
                            tabTitle: tabTitle,
                            displayPath: displayPath,
                            activityState: effectiveState,
                            terminalText: preservedTerminalText,
                            segmentIndex: segNumber,
                            isSealed: false,
                            pendingPrompt: preservedTerminalText.isEmpty ? existing.pendingTurnPrompt : nil,
                            blockID: blockID,
                            allowInboundControl: allowInbound,
                            mentionOpenID: cardMentionID,
                            footer: cardFooter,
                            cursorQuestionSignature: liveCursorQuestion?.signature
                        )
                        if sig != buffer.lastSentPayloadByCardID[tailCardID] {
                            if completionMentionTarget != nil || force || stateTransition || liveCursorQuestion != nil || minPatchIntervalElapsed(for: pane.id, now: now) {
                                let cardData = try FeishuStreamingCardBuilder.buildTerminalSegmentCardData(
                                    agentName: agentName,
                                    tabTitle: tabTitle,
                                    displayPath: displayPath,
                                    activityState: effectiveState,
                                    terminalText: preservedTerminalText,
                                    segmentIndex: segNumber,
                                    isSealed: false,
                                    pendingPrompt: preservedTerminalText.isEmpty ? existing.pendingTurnPrompt : nil,
                                    blockID: blockID,
                                    allowInboundControl: allowInbound,
                                    mentionOpenID: cardMentionID,
                                    displayOptions: currentDisplayOptions,
                                    footer: cardFooter,
                                    cursorQuestion: liveCursorQuestion
                                )
                                let repostedCardID = completionMentionTarget != nil
                                    ? await repostFinishedTurnCard(tailCardID, for: existing, cardData: cardData)
                                    : nil
                                if repostedCardID == nil {
                                    do {
                                        try await messaging.patchCard(
                                            messageID: tailCardID,
                                            cardData: cardData,
                                            preferences: env.preferences()
                                        )
                                    } catch {
                                        noteCardSendFailure(error, cardID: tailCardID, paneID: pane.id, buffer: &buffer, now: now)
                                        topicStore.paneStates[pane.id]?.streamBuffer = buffer
                                        topicStore.paneStates[pane.id]?.lastSyncedSnapshot = nil
                                        throw error
                                    }
                                    topicStore.paneStates[pane.id]?.sendFailure = nil
                                }
                                guard topicStore.binding(for: pane.id)?.rootMessageID == existing.rootMessageID else {
                                    return topicStore.binding(for: pane.id)
                                }
                                if let repostedCardID {
                                    buffer.replaceCardID(tailCardID, with: repostedCardID)
                                    existing.appendHistoricalCardID(repostedCardID)
                                    if existing.streamingMessageID == tailCardID {
                                        existing.streamingMessageID = repostedCardID
                                    }
                                    didAddEmptyCard = true
                                }
                                buffer.recordSentPayload(sig, forCardID: repostedCardID ?? tailCardID, isSealed: false)
                                topicStore.paneStates[pane.id, default: FeishuPaneState()].streamBuffer = buffer
                                topicStore.paneStates[pane.id, default: FeishuPaneState()].lastPatchTime = Date()
                                topicStore.applyBindingTailState(
                                    binding: &existing,
                                    paneID: pane.id,
                                    rawSignature: sig,
                                    segmentIndex: segNumber,
                                    pendingPrompt: preservedTerminalText.isEmpty ? existing.pendingTurnPrompt : nil,
                                    mentionOpenID: cardMentionID,
                                    terminalText: preservedTerminalText
                                )
                                didMutateEmptyBranch = true
                                if completionMentionTarget != nil {
                                    if let turnElapsed {
                                        topicStore.paneStates[pane.id, default: FeishuPaneState()].lastCompletedTurnElapsedSeconds = turnElapsed
                                    }
                                    consumeTurnCompletionMentionTracking(
                                        binding: &existing,
                                        paneID: pane.id,
                                        completedCardID: repostedCardID ?? tailCardID,
                                        activityState: effectiveState
                                    )
                                }
                            } else {
                                didDeferEmptyTailPatch = true
                            }
                        } else if completionMentionTarget != nil {
                            if let turnElapsed {
                                topicStore.paneStates[pane.id, default: FeishuPaneState()].lastCompletedTurnElapsedSeconds = turnElapsed
                            }
                            consumeTurnCompletionMentionTracking(
                                binding: &existing,
                                paneID: pane.id,
                                completedCardID: tailCardID,
                                activityState: effectiveState
                            )
                            didMutateEmptyBranch = true
                        }
                    } else if completionMentionTarget != nil {
                        consumeTurnCompletionMentionTracking(binding: &existing, paneID: pane.id)
                        didMutateEmptyBranch = true
                    }
                } else if topicStore.paneStates[pane.id]?.didSplitAfterProactiveSendInCurrentTurn == true {
                    // The active progress card was already sealed before a same-conversation
                    // `fugue feishu send`, and the agent produced no further output after sending.
                    // Consume turn-completion tracking without posting an empty placeholder card.
                    if completionMentionTarget != nil {
                        let turnElapsed = resolvedTurnElapsedSeconds(
                            for: existing,
                            paneID: pane.id,
                            isTurnCompleted: effectiveState != .working,
                            now: now
                        )
                        if let turnElapsed {
                            topicStore.paneStates[pane.id, default: FeishuPaneState()].lastCompletedTurnElapsedSeconds = turnElapsed
                        }
                        consumeTurnCompletionMentionTracking(binding: &existing, paneID: pane.id)
                        didMutateEmptyBranch = true
                    }
                } else if !existing.rootMessageID.isEmpty,
                          (existing.historicalCardIDs?.isEmpty ?? true)
                            || existing.pendingTurnPrompt != nil
                            || completionMentionTarget != nil {
                    if force || completionMentionTarget != nil || minPatchIntervalElapsed(for: pane.id, now: now) {
                        let isTurnCompleted = effectiveState != .working
                        let turnElapsed = resolvedTurnElapsedSeconds(
                            for: existing,
                            paneID: pane.id,
                            isTurnCompleted: isTurnCompleted,
                            now: now
                        )
                        let cardFooter = resolveCardFooter(
                            pane: pane,
                            workspaceName: workspaceName,
                            agentName: agentName,
                            sessionKey: existing.agentSessionKey ?? topicStore.paneStates[pane.id]?.activeAgentSessionKey,
                            isFinalTurnCard: true,
                            isTurnCompleted: isTurnCompleted,
                            elapsedSeconds: turnElapsed,
                            preferences: currentPrefs,
                            now: now
                        )
                        let sig = FeishuTopicStore.segmentPayloadSignature(
                            agentName: agentName,
                            tabTitle: tabTitle,
                            displayPath: displayPath,
                            activityState: effectiveState,
                            terminalText: "",
                            segmentIndex: 1,
                            isSealed: false,
                            pendingPrompt: existing.pendingTurnPrompt,
                            blockID: blockID,
                            allowInboundControl: allowInbound,
                            mentionOpenID: completionMentionTarget,
                            footer: cardFooter
                        )
                        let cardData = try FeishuStreamingCardBuilder.buildTerminalSegmentCardData(
                            agentName: agentName,
                            tabTitle: tabTitle,
                            displayPath: displayPath,
                            activityState: effectiveState,
                            terminalText: "",
                            segmentIndex: 1,
                            isSealed: false,
                            pendingPrompt: existing.pendingTurnPrompt,
                            blockID: blockID,
                            allowInboundControl: allowInbound,
                            mentionOpenID: completionMentionTarget,
                            displayOptions: currentDisplayOptions,
                            footer: cardFooter
                        )
                        if let replyID = await sendSessionCardWithRetry(
                            for: existing,
                            cardData: cardData
                        ) {
                            guard topicStore.binding(for: pane.id)?.rootMessageID == existing.rootMessageID else {
                                return topicStore.binding(for: pane.id)
                            }
                            buffer.segmentCardIDs.append(replyID)
                            buffer.recordSentPayload(sig, forCardID: replyID, isSealed: false)
                            topicStore.paneStates[pane.id, default: FeishuPaneState()].streamBuffer = buffer
                            existing.appendHistoricalCardID(replyID)
                            existing.streamingMessageID = replyID
                            topicStore.applyBindingTailState(
                                binding: &existing,
                                paneID: pane.id,
                                rawSignature: sig,
                                segmentIndex: 1,
                                pendingPrompt: existing.pendingTurnPrompt,
                                mentionOpenID: completionMentionTarget,
                                terminalText: ""
                            )
                            topicStore.paneStates[pane.id, default: FeishuPaneState()].lastPatchTime = Date()
                            didMutateEmptyBranch = true
                            didAddEmptyCard = true
                            if completionMentionTarget != nil {
                                if let turnElapsed {
                                    topicStore.paneStates[pane.id, default: FeishuPaneState()].lastCompletedTurnElapsedSeconds = turnElapsed
                                }
                                consumeTurnCompletionMentionTracking(
                                    binding: &existing,
                                    paneID: pane.id,
                                    completedCardID: replyID,
                                    activityState: effectiveState
                                )
                            }
                        }
                    } else {
                        didDeferEmptyTailPatch = true
                    }
                }
                guard topicStore.binding(for: pane.id)?.rootMessageID == existing.rootMessageID else {
                    return topicStore.binding(for: pane.id)
                }
                recordSyncedRevisionAndScheduleCatchUp(
                    for: pane.id,
                    revision: syncedRevision,
                    initialTrackAFile: initialTrackAFile,
                    trackAReadFailed: trackAReadFailed,
                    deferredForRateLimit: didDeferEmptyTailPatch,
                    incompleteSliceBacklog: false,
                    sendFailed: false,
                    effectiveState: effectiveState,
                    didCompleteTurnViaHookOrOSC: completionMentionTarget != nil && (turnCompletedViaHook || liveOscState == .done || oscState == .done),
                    transcriptStillStreaming: activeTranscript?.turnState == .streaming
                )
                existing.workspaceName = workspaceName
                existing.tabTitle = tabTitle
                existing.agentName = agentName
                existing.displayPath = displayPath
                existing.activityState = effectiveState
                let structuralChange = didAddEmptyCard || rootMetaChanged || stateTransition || didUpdateTurnTracking
                if structuralChange {
                    existing.lastUpdatedAt = Date()
                }
                if existing != topicStore.binding(for: pane.id) || didMutateEmptyBranch {
                    topicStore.setBinding(existing, for: pane.id)
                    topicStore.persistBindings(immediate: didAddEmptyCard)
                }
                recordGroupBindingLastAgent(existing.agentName, sessionKey: existing.agentSessionKey, forPane: pane.id)
            noteAgentSetup(of: pane)
                return existing
            }

            var activeClassifiedSegments = classifiedSegments
            var activeSlices = slices
            var activeSegments = segments

            // If classified segments contracted so the final live segment would map onto an already-sealed
            // card (e.g. Track A step-cap trimming, scrollback eviction, or toggling tool/thinking display),
            // retire the stale leading sealed cards so updates and turn completion always reach an active
            // unsealed card (or open a fresh card when every prior card was already sealed).
            if !activeClassifiedSegments.isEmpty,
               activeClassifiedSegments.count <= buffer.segmentCardIDs.count,
               buffer.sealedCardIDs.contains(buffer.segmentCardIDs[activeClassifiedSegments.count - 1]) {
                let leadingSealedCount = buffer.segmentCardIDs.firstIndex(where: { !buffer.sealedCardIDs.contains($0) })
                    ?? buffer.segmentCardIDs.count
                if leadingSealedCount > 0 {
                    let lastIdx = activeClassifiedSegments.count - 1
                    let canAdvanceToTailBoundary = lastIdx > 0
                        && activeSlices.count == activeClassifiedSegments.count
                        && activeSlices[lastIdx].startLine >= activeSlices[lastIdx - 1].endLine
                        && activeSlices[lastIdx].startLine > 0
                        && Self.hasBalancedCodeFences(in: deltaLines, before: activeSlices[lastIdx].startLine)
                    if canAdvanceToTailBoundary {
                        let echoStripped = max(0, rawDeltaLines.count - deltaLines.count)
                        buffer.retireLeadingSealedCards(
                            sealedCount: leadingSealedCount,
                            nextGroupStartOffsetInDelta: activeSlices[lastIdx].startLine,
                            echoStrippedCount: echoStripped,
                            deltaLines: deltaLines
                        )
                        activeClassifiedSegments = [activeClassifiedSegments[lastIdx]]
                        activeSlices = [activeSlices[lastIdx]]
                        activeSegments = [activeSegments[lastIdx]]
                        topicStore.paneStates[pane.id, default: FeishuPaneState()].lastObservedTurnText = activeSegments.joined(separator: "\u{1E}")
                    } else {
                        buffer.retireLeadingSealedCards(sealedCount: leadingSealedCount)
                    }
                }
            }

            let targetCount = min(activeClassifiedSegments.count, buffer.segmentCardIDs.count + Self.maxNewRepliesPerTick)
            let completionMentionTarget: String? = (targetCount >= activeClassifiedSegments.count)
                ? pendingTurnCompletionMentionOpenID(for: existing, effectiveState: effectiveState)
                : nil
            var didMutateRemote = false
            var didAddNewCard = false
            var didDeferPatchForRateLimit = false
            var sentCardDetailsByID: [String: (segmentIndex: Int, mentionOpenID: String?, terminalText: String)] = [:]
            // A send that fails ends the pass, but not before what the pass already sent is stored
            // below: cards left only in the local `buffer` would be posted again on the next pass.
            var sendError: Error?

            sendLoop: for idx in 0..<targetCount {
                if idx < buffer.segmentCardIDs.count {
                    let existingCardID = buffer.segmentCardIDs[idx]
                    if buffer.sealedCardIDs.contains(existingCardID) {
                        continue
                    }
                }

                let classifiedSegment = activeClassifiedSegments[idx]
                let segText = classifiedSegment.text
                let segNumber = buffer.compactedSegmentCount + idx + 1
                let isSealed = idx < activeClassifiedSegments.count - 1
                let isFinalTurnCard = !isSealed && (idx == activeClassifiedSegments.count - 1)
                let cardState: FeishuAgentActivityState = isSealed ? .done : effectiveState
                let existingCardMention: String? = {
                    guard idx < buffer.segmentCardIDs.count else { return nil }
                    let cardID = buffer.segmentCardIDs[idx]
                    if let parsedMention = buffer.lastSentPayloadByCardID[cardID]
                        .flatMap({ FeishuTopicStore.parseSegmentPayloadSignature($0)?.mentionOpenID }) {
                        return parsedMention
                    }
                    return cardID == existing.streamingMessageID ? existing.lastMentionOpenID : nil
                }()
                let sealedPriorTurnMention: String? = {
                    guard isSealed,
                          existingCardMention == nil,
                          idx + 1 < activeClassifiedSegments.count,
                          activeClassifiedSegments[idx + 1].startsWithUserPrompt,
                          !classifiedSegment.isStartupBannerOnly,
                          !classifiedSegment.isPromptOnly else {
                        return nil
                    }
                    return authPolicy.resolvedMentionOpenID(
                        preferred: priorPendingMention ?? priorNotifyOpenID ?? existing.notifyOpenID,
                        preferences: currentPrefs,
                        botOpenID: botOpenID
                    )
                }()
                let cardMentionID: String? = isFinalTurnCard
                    ? (completionMentionTarget ?? existingCardMention)
                    : (existingCardMention ?? sealedPriorTurnMention)
                let isTurnCompleted = isFinalTurnCard && effectiveState != .working
                let turnElapsed = resolvedTurnElapsedSeconds(
                    for: existing,
                    paneID: pane.id,
                    isTurnCompleted: isTurnCompleted,
                    now: now
                )
                let cardFooter = resolveCardFooter(
                    pane: pane,
                    workspaceName: workspaceName,
                    agentName: agentName,
                    sessionKey: existing.agentSessionKey ?? topicStore.paneStates[pane.id]?.activeAgentSessionKey,
                    isFinalTurnCard: isFinalTurnCard,
                    isTurnCompleted: isTurnCompleted,
                    elapsedSeconds: turnElapsed,
                    preferences: currentPrefs,
                    now: now
                )
                let activeCardCursorQuestion = isFinalTurnCard ? liveCursorQuestion : nil
                let sig = FeishuTopicStore.segmentPayloadSignature(
                    agentName: agentName,
                    tabTitle: tabTitle,
                    displayPath: displayPath,
                    activityState: cardState,
                    terminalText: segText,
                    segmentIndex: segNumber,
                    isSealed: isSealed,
                    pendingPrompt: nil,
                    blockID: blockID,
                    allowInboundControl: allowInbound,
                    mentionOpenID: cardMentionID,
                    footer: cardFooter,
                    cursorQuestionSignature: activeCardCursorQuestion?.signature
                )

                if idx < buffer.segmentCardIDs.count {
                    let cardID = buffer.segmentCardIDs[idx]
                    let previousSig = buffer.lastSentPayloadByCardID[cardID]
                    let isTurnCompletionPatch = isFinalTurnCard && completionMentionTarget != nil
                    if sig != previousSig {
                        let shouldPatchNow = isSealed
                            || force
                            || stateTransition
                            || activeCardCursorQuestion != nil
                            || isTurnCompletionPatch
                            || previousSig == nil
                            || minPatchIntervalElapsed(for: pane.id)
                        if shouldPatchNow {
                            let cardData: Data
                            do {
                                cardData = try FeishuStreamingCardBuilder.buildTerminalSegmentCardData(
                                    agentName: agentName,
                                    tabTitle: tabTitle,
                                    displayPath: displayPath,
                                    activityState: cardState,
                                    terminalText: segText,
                                    segmentIndex: segNumber,
                                    isSealed: isSealed,
                                    pendingPrompt: nil,
                                    blockID: blockID,
                                    allowInboundControl: allowInbound,
                                    mentionOpenID: cardMentionID,
                                    preclassifiedVisibleItems: classifiedSegment.visibleItems,
                                    displayOptions: currentDisplayOptions,
                                    footer: cardFooter,
                                    cursorQuestion: activeCardCursorQuestion
                                )
                            } catch {
                                noteCardSendFailure(error, cardID: cardID, paneID: pane.id, buffer: &buffer, now: now)
                                sendError = error
                                break sendLoop
                            }
                            let repostedCardID = isTurnCompletionPatch
                                ? await repostFinishedTurnCard(cardID, for: existing, cardData: cardData)
                                : nil
                            if repostedCardID == nil {
                                do {
                                    try await messaging.patchCard(
                                        messageID: cardID,
                                        cardData: cardData,
                                        preferences: env.preferences()
                                    )
                                } catch {
                                    noteCardSendFailure(error, cardID: cardID, paneID: pane.id, buffer: &buffer, now: now)
                                    sendError = error
                                    break sendLoop
                                }
                            }
                            guard topicStore.binding(for: pane.id)?.rootMessageID == existing.rootMessageID else {
                                return topicStore.binding(for: pane.id)
                            }
                            let sentCardID = repostedCardID ?? cardID
                            if let repostedCardID {
                                buffer.replaceCardID(cardID, with: repostedCardID)
                                existing.appendHistoricalCardID(repostedCardID)
                                if existing.streamingMessageID == cardID {
                                    existing.streamingMessageID = repostedCardID
                                }
                                didAddNewCard = true
                            }
                            buffer.recordSentPayload(sig, forCardID: sentCardID, isSealed: isSealed)
                            sentCardDetailsByID[sentCardID] = (segNumber, cardMentionID, segText)
                            topicStore.paneStates[pane.id, default: FeishuPaneState()].lastPatchTime = Date()
                            didMutateRemote = true
                            if isTurnCompletionPatch {
                                if let turnElapsed {
                                    topicStore.paneStates[pane.id, default: FeishuPaneState()].lastCompletedTurnElapsedSeconds = turnElapsed
                                }
                                consumeTurnCompletionMentionTracking(
                                    binding: &existing,
                                    paneID: pane.id,
                                    completedCardID: sentCardID,
                                    activityState: cardState
                                )
                            }
                        } else {
                            didDeferPatchForRateLimit = true
                        }
                    } else if isTurnCompletionPatch {
                        if let turnElapsed {
                            topicStore.paneStates[pane.id, default: FeishuPaneState()].lastCompletedTurnElapsedSeconds = turnElapsed
                        }
                        consumeTurnCompletionMentionTracking(
                            binding: &existing,
                            paneID: pane.id,
                            completedCardID: cardID,
                            activityState: cardState
                        )
                        didMutateRemote = true
                    }
                } else {
                    let newReplyID: String
                    do {
                        let cardData = try FeishuStreamingCardBuilder.buildTerminalSegmentCardData(
                            agentName: agentName,
                            tabTitle: tabTitle,
                            displayPath: displayPath,
                            activityState: cardState,
                            terminalText: segText,
                            segmentIndex: segNumber,
                            isSealed: isSealed,
                            pendingPrompt: nil,
                            blockID: blockID,
                            allowInboundControl: allowInbound,
                            mentionOpenID: cardMentionID,
                            preclassifiedVisibleItems: classifiedSegment.visibleItems,
                            displayOptions: currentDisplayOptions,
                            footer: cardFooter,
                            cursorQuestion: activeCardCursorQuestion
                        )
                        newReplyID = try await sendSessionCard(
                            for: existing,
                            cardData: cardData
                        )
                    } catch {
                        noteCardSendFailure(error, cardID: nil, paneID: pane.id, buffer: &buffer, now: now)
                        sendError = error
                        break sendLoop
                    }
                    guard topicStore.binding(for: pane.id)?.rootMessageID == existing.rootMessageID else {
                        return topicStore.binding(for: pane.id)
                    }
                    buffer.segmentCardIDs.append(newReplyID)
                    buffer.recordSentPayload(sig, forCardID: newReplyID, isSealed: isSealed)
                    sentCardDetailsByID[newReplyID] = (segNumber, cardMentionID, segText)
                    existing.appendHistoricalCardID(newReplyID)
                    existing.streamingMessageID = newReplyID
                    topicStore.paneStates[pane.id, default: FeishuPaneState()].lastPatchTime = Date()
                    topicStore.paneStates[pane.id]?.didSplitAfterProactiveSendInCurrentTurn = false
                    didMutateRemote = true
                    didAddNewCard = true
                    if isFinalTurnCard && completionMentionTarget != nil {
                        if let turnElapsed {
                            topicStore.paneStates[pane.id, default: FeishuPaneState()].lastCompletedTurnElapsedSeconds = turnElapsed
                        }
                        consumeTurnCompletionMentionTracking(
                            binding: &existing,
                            paneID: pane.id,
                            completedCardID: newReplyID,
                            activityState: cardState
                        )
                    }
                }
            }

            guard topicStore.binding(for: pane.id)?.rootMessageID == existing.rootMessageID else {
                return topicStore.binding(for: pane.id)
            }

            var compactedThisTick = 0
            if buffer.segmentCardIDs.count > 1, activeSlices.count == activeSegments.count {
                let maxCandidate = min(buffer.segmentCardIDs.count - 1, activeSlices.count - 1)
                if maxCandidate >= 1 {
                    for candidate in stride(from: maxCandidate, through: 1, by: -1) {
                        let allSealed = (0..<candidate).allSatisfy {
                            buffer.sealedCardIDs.contains(buffer.segmentCardIDs[$0])
                        }
                        let isGroupBoundary = activeSlices[candidate].startLine >= activeSlices[candidate - 1].endLine
                            && activeSlices[candidate].startLine > 0
                            && Self.hasBalancedCodeFences(in: deltaLines, before: activeSlices[candidate].startLine)
                        if allSealed && isGroupBoundary {
                            let echoStripped = max(0, rawDeltaLines.count - deltaLines.count)
                            buffer.compactSealedPrefix(
                                sealedCount: candidate,
                                nextGroupStartOffsetInDelta: activeSlices[candidate].startLine,
                                echoStrippedCount: echoStripped,
                                deltaLines: deltaLines
                            )
                            compactedThisTick = candidate
                            break
                        }
                    }
                }
            }
            if compactedThisTick > 0 {
                topicStore.paneStates[pane.id, default: FeishuPaneState()].lastObservedTurnText = activeSegments.dropFirst(compactedThisTick).joined(separator: "\u{1E}")
            }

            topicStore.paneStates[pane.id, default: FeishuPaneState()].streamBuffer = buffer
            if !buffer.segmentCardIDs.isEmpty {
                let adjustedTarget = max(0, targetCount - compactedThisTick)
                let activeIdx = min(max(0, adjustedTarget - 1), buffer.segmentCardIDs.count - 1)
                let activeCardID = buffer.segmentCardIDs[activeIdx]
                existing.streamingMessageID = activeCardID
                existing.appendHistoricalCardID(activeCardID)
                if let latestSig = buffer.lastSentPayloadByCardID[activeCardID] {
                    if let detail = sentCardDetailsByID[activeCardID] {
                        topicStore.applyBindingTailState(
                            binding: &existing,
                            paneID: pane.id,
                            rawSignature: latestSig,
                            segmentIndex: detail.segmentIndex,
                            pendingPrompt: nil,
                            mentionOpenID: detail.mentionOpenID,
                            terminalText: detail.terminalText
                        )
                    } else if let parsed = FeishuTopicStore.parseSegmentPayloadSignature(latestSig) {
                        topicStore.applyBindingTailState(
                            binding: &existing,
                            paneID: pane.id,
                            rawSignature: latestSig,
                            segmentIndex: parsed.segmentIndex,
                            pendingPrompt: parsed.pendingPrompt,
                            mentionOpenID: parsed.mentionOpenID,
                            terminalText: parsed.terminalText
                        )
                    } else if latestSig.hasPrefix(FeishuTerminalStreamBuffer.sha256Prefix) {
                        existing.lastSignature = latestSig
                        existing.lastSegmentIndex = buffer.compactedSegmentCount + activeIdx + 1
                    }
                }
            }
            if sendError == nil, didMutateRemote {
                topicStore.paneStates[pane.id]?.sendFailure = nil
            }
            recordSyncedRevisionAndScheduleCatchUp(
                for: pane.id,
                revision: syncedRevision,
                initialTrackAFile: initialTrackAFile,
                trackAReadFailed: trackAReadFailed,
                deferredForRateLimit: didDeferPatchForRateLimit,
                incompleteSliceBacklog: targetCount < activeSegments.count,
                sendFailed: sendError != nil,
                effectiveState: effectiveState,
                didCompleteTurnViaHookOrOSC: completionMentionTarget != nil && (turnCompletedViaHook || liveOscState == .done || oscState == .done),
                transcriptStillStreaming: activeTranscript?.turnState == .streaming
            )
            existing.workspaceName = workspaceName
            existing.tabTitle = tabTitle
            existing.agentName = agentName
            existing.displayPath = displayPath
            existing.activityState = effectiveState
            let structuralChange = didAddNewCard || stateTransition || didUpdateTurnTracking || rootMetaChanged
            if structuralChange {
                existing.lastUpdatedAt = Date()
            }
            if existing != topicStore.binding(for: pane.id) || didMutateRemote {
                topicStore.setBinding(existing, for: pane.id)
                topicStore.persistBindings(immediate: didAddNewCard)
            }
            recordGroupBindingLastAgent(existing.agentName, sessionKey: existing.agentSessionKey, forPane: pane.id)
            noteAgentSetup(of: pane)
            if let sendError {
                throw sendError
            }
            return existing
        } else if allowCreateTopic {
            let effectiveState = Self.resolveEffectiveActivityState(
                from: pane,
                activityLines: rawActivityLines,
                pendingTurnSentAt: nil
            )
            if let sessionKey = probedSessionKey {
                topicStore.paneStates[pane.id, default: FeishuPaneState()].activeAgentSessionKey = sessionKey
            }
            if let previousPaneID = pane.restoredFromPaneID {
                topicStore.migrateGroupBinding(fromPaneID: previousPaneID, toPaneID: pane.id)
                topicStore.migratePaneRoute(fromPaneID: previousPaneID, toPaneID: pane.id)
            }
            let paneGroup = activeGroupBinding(forPane: pane.id)
            // A flat group binding wins; otherwise a CLI route sends the pane's topics to its group.
            let paneRoute = paneGroup == nil ? topicStore.paneRoute(forPane: pane.id) : nil

            if var revived = topicStore.takeResumableBinding(
                for: pane,
                probedSessionKey: probedSessionKey,
                isPaneLive: { self.locatePane($0) != nil },
                onClearStalePane: { _ = self.clearPaneState(for: $0) }
            ), Self.pointRevivedBinding(
                &revived,
                atGroup: paneGroup,
                groupLayout: sessionLayout(forChatType: "group", chatID: paneGroup?.chatID),
                routedChatID: paneRoute?.chatID
            ) {
                pane.restoredFromPaneID = nil
                pane.restoredAgentSessionKey = nil
                topicStore.clearExitedRootMessageIDs(revived.allRootMessageIDs)
                let observedAgent = Self.isAgentRunningInForeground(pane)
                let revivedAgentName = Self.resolveAgentDisplayName(for: pane, preserving: revived.agentName)
                revived.paneID = pane.id
                revived.blockID = blockID
                revived.workspaceName = workspaceName
                revived.tabTitle = tabTitle
                revived.agentName = revivedAgentName
                revived.displayPath = displayPath
                revived.activityState = effectiveState
                revived.agentSessionKey = probedSessionKey ?? revived.agentSessionKey
                revived.agentOwnSetup = nil
                if let detected = CodingAgent.detect(text: revivedAgentName) {
                    pane.restoredAgentKind = detected.rawValue
                }
                recordGroupBindingLastAgent(revivedAgentName, sessionKey: revived.agentSessionKey, forPane: pane.id)
                revived.lastUpdatedAt = Date()
                revived.hasObservedForegroundAgent = observedAgent ? true : nil
                revived.pendingTurnPrompt = nil
                revived.previousTurnPromptBaseline = nil
                revived.pendingTurnSentAt = nil
                revived.pendingCompletionNotifyOpenID = nil
                revived.pendingCompletionIsLocalTurn = nil
                revived.pendingTurnStartedAt = nil
                revived.hasObservedTurnWorkingOrOutput = nil
                revived.turnLaunchCommand = nil

                var revivedBuffer = FeishuTerminalStreamBuffer()
                revivedBuffer.initializeOnBind(
                    cleanLines: cleanLines,
                    initialCardID: nil,
                    suppressHistoricalReplay: true
                )
                if let key = revived.agentSessionKey {
                    topicStore.paneStates[pane.id, default: FeishuPaneState()].activeAgentSessionKey = key
                }
                let hadTrackAOnRevive = topicStore.paneStates[pane.id]?.lastTrackAStream != nil
                topicStore.paneStates[pane.id, default: FeishuPaneState()].streamBuffer = revivedBuffer
                topicStore.paneStates[pane.id, default: FeishuPaneState()].revivedAt = now
                topicStore.paneStates[pane.id, default: FeishuPaneState()].awaitingRevivedTrackABaseline = !hadTrackAOnRevive
                topicStore.paneStates[pane.id, default: FeishuPaneState()].pendingRevivedTrackATransition = false
                topicStore.paneStates[pane.id, default: FeishuPaneState()].awaitingRevivedInitialContent = !hadTrackAOnRevive && effectiveState == .idle
                topicStore.paneStates[pane.id, default: FeishuPaneState()].resumeSettleUntil = now.addingTimeInterval(15.0)
                topicStore.paneStates[pane.id, default: FeishuPaneState()].lastObservedTurnText = ""
                topicStore.paneStates[pane.id, default: FeishuPaneState()].lastPatchTime = Date()
                recordSyncedRevisionAndScheduleCatchUp(
                    for: pane.id,
                    revision: syncedRevision,
                    initialTrackAFile: initialTrackAFile,
                    trackAReadFailed: trackAReadFailed,
                    deferredForRateLimit: false,
                    incompleteSliceBacklog: false,
                    sendFailed: false,
                    effectiveState: effectiveState,
                    didCompleteTurnViaHookOrOSC: false,
                    transcriptStillStreaming: false
                )
                if oscState == .working {
                    topicStore.paneStates[pane.id, default: FeishuPaneState()].observedOSCWorking = true
                }
                topicStore.setBinding(revived, for: pane.id)
                ensureTickTimer()
                topicStore.persistBindings(immediate: true)
                await patchAllTopicRootCards(for: revived, activityState: effectiveState)
                return revived
            }

            pane.restoredFromPaneID = nil
            pane.restoredAgentSessionKey = nil
            let suppressInitialHistory = Self.looksLikeResumedSessionOnBind(cleanLines: cleanLines, rawActivityLines: rawActivityLines)
            if FeishuTerminalOutputSegmenter.isInteractiveResumePickerScreen(cleanLines) {
                topicStore.paneStates[pane.id, default: FeishuPaneState()].isAwaitingResumeSelection = true
            }
            var buffer = FeishuTerminalStreamBuffer()
            buffer.initializeOnBind(
                cleanLines: cleanLines,
                initialCardID: nil,
                suppressHistoricalReplay: suppressInitialHistory
            )
            let deltaLines = buffer.ingest(cleanLines: cleanLines)
            let bindDisplayOptions = env.preferences().outputDisplayOptions
            let initialClassified: [FeishuClassifiedSegment]
            if deltaLines.isEmpty {
                initialClassified = []
            } else {
                let linesToClassify = deltaLines
                initialClassified = await Task.detached(priority: .utility) {
                    FeishuOutputClassifier.segmentClassifiedForFeishuCards(
                        lines: linesToClassify,
                        displayOptions: bindDisplayOptions
                    )
                }.value
                let refreshedPrefs = env.preferences()
                guard refreshedPrefs.enabled && refreshedPrefs.hasCredentials, !pane.isClosed, topicStore.binding(for: pane.id) == nil else {
                    return topicStore.binding(for: pane.id)
                }
            }
            let segments = initialClassified.map(\.text)

            let activePrefs = env.preferences()
            let target = defaultTarget(activePrefs)
            // A pane bound to a flat group publishes there, a routed pane opens a topic in its
            // route's group, and any other pane uses the default target.
            let explicitChatID = paneGroup?.chatID ?? paneRoute?.chatID
            let defaultChatID = explicitChatID ?? target.chatID
            let defaultChatType = explicitChatID == nil ? target.chatType : "group"
            let layout: FeishuSessionLayout = paneRoute != nil
                ? .topic
                : sessionLayout(forChatType: defaultChatType, chatID: defaultChatID)
            let webOpts = webTerminalCardOptions(
                for: pane.id,
                chatType: defaultChatType,
                chatID: defaultChatID
            )
            let mentionID = authPolicy.resolvedMentionOpenID(preferences: activePrefs, botOpenID: botOpenID)
            let requiresMention = await groupRequiresBotMention(isGroup: defaultChatType != "p2p", chatID: defaultChatID)
            let rootCardData = try FeishuStreamingCardBuilder.buildTopicRootCardData(
                agentName: agentName,
                tabTitle: tabTitle,
                workspaceName: workspaceName,
                displayPath: displayPath,
                activityState: effectiveState,
                blockID: blockID,
                allowInboundControl: allowInbound,
                webTerminalURL: webOpts.url,
                enableWebTerminalCallback: webOpts.enableCallback,
                enableShareToGroupCallback: allowInbound,
                requiresGroupBotMention: requiresMention,
                botMentionName: env.botDisplayName(),
                mentionScopeMissing: groupMentionScopeMissing,
                layout: layout
            )
            let rootID = try await messaging.postCard(
                cardData: rootCardData,
                preferences: activePrefs,
                receiveIDOverride: explicitChatID,
                receiveIDTypeOverride: explicitChatID == nil ? nil : FeishuReceiveIDType.chatID.rawValue
            )
            let postPrefs = env.preferences()
            guard postPrefs.enabled && postPrefs.hasCredentials, !pane.isClosed, topicStore.binding(for: pane.id) == nil else {
                return topicStore.binding(for: pane.id)
            }

            let observedAgent = Self.isAgentRunningInForeground(pane)
            var binding = FeishuTopicBinding(
                paneID: pane.id,
                blockID: blockID,
                rootMessageID: rootID,
                streamingMessageID: rootID,
                workspaceName: workspaceName,
                tabTitle: tabTitle,
                agentName: agentName,
                displayPath: displayPath,
                activityState: effectiveState,
                lastSignature: "",
                lastUpdatedAt: Date(),
                chatID: defaultChatID,
                chatType: defaultChatType,
                notifyOpenID: mentionID,
                pendingCompletionNotifyOpenID: effectiveState == .working ? mentionID : nil,
                pendingCompletionIsLocalTurn: effectiveState == .working ? true : nil,
                pendingTurnStartedAt: effectiveState == .working ? Date() : nil,
                hasObservedTurnWorkingOrOutput: effectiveState == .working ? true : nil,
                hasObservedForegroundAgent: observedAgent ? true : nil,
                agentSessionKey: probedSessionKey
            )
            binding.recordRootThread(messageID: rootID, chatID: defaultChatID, chatType: defaultChatType, layout: layout)
            if let detected = CodingAgent.detect(text: agentName) {
                pane.restoredAgentKind = detected.rawValue
            }
            recordGroupBindingLastAgent(agentName, sessionKey: probedSessionKey, forPane: pane.id)
            topicStore.paneStates[pane.id, default: FeishuPaneState()].lastObservedTurnText = segments.joined(separator: "\u{1E}")
            if oscState == .working {
                topicStore.paneStates[pane.id, default: FeishuPaneState()].observedOSCWorking = true
            }

            let initialCount = initialClassified.isEmpty ? 1 : min(initialClassified.count, Self.maxNewRepliesPerTick)
            var latestInitialTail: (rawSignature: String, segmentIndex: Int, terminalText: String)?
            for idx in 0..<initialCount {
                let classified: FeishuClassifiedSegment? = idx < initialClassified.count ? initialClassified[idx] : nil
                let segText = classified?.text ?? ""
                let segNumber = idx + 1
                let isSealed = idx < segments.count - 1
                let cardState: FeishuAgentActivityState = isSealed ? .done : effectiveState
                let segCardData = try FeishuStreamingCardBuilder.buildTerminalSegmentCardData(
                    agentName: agentName,
                    tabTitle: tabTitle,
                    displayPath: displayPath,
                    activityState: cardState,
                    terminalText: segText,
                    segmentIndex: segNumber,
                    isSealed: isSealed,
                    pendingPrompt: nil,
                    blockID: blockID,
                    allowInboundControl: allowInbound,
                    mentionOpenID: nil,
                    preclassifiedVisibleItems: classified?.visibleItems,
                    displayOptions: bindDisplayOptions
                )
                let sig = FeishuTopicStore.segmentPayloadSignature(
                    agentName: agentName,
                    tabTitle: tabTitle,
                    displayPath: displayPath,
                    activityState: cardState,
                    terminalText: segText,
                    segmentIndex: segNumber,
                    isSealed: isSealed,
                    pendingPrompt: nil,
                    blockID: blockID,
                    allowInboundControl: allowInbound,
                    mentionOpenID: nil
                )

                if let replyID = await sendSessionCardWithRetry(
                    for: binding,
                    cardData: segCardData
                ) {
                    let replyPrefs = env.preferences()
                    guard replyPrefs.enabled && replyPrefs.hasCredentials, !pane.isClosed, topicStore.binding(for: pane.id) == nil else {
                        return topicStore.binding(for: pane.id)
                    }
                    buffer.segmentCardIDs.append(replyID)
                    buffer.recordSentPayload(sig, forCardID: replyID, isSealed: isSealed)
                    binding.appendHistoricalCardID(replyID)
                    binding.streamingMessageID = replyID
                    latestInitialTail = (sig, segNumber, segText)
                } else {
                    break
                }
            }

            let commitPrefs = env.preferences()
            guard commitPrefs.enabled && commitPrefs.hasCredentials, !pane.isClosed, topicStore.binding(for: pane.id) == nil else {
                return topicStore.binding(for: pane.id)
            }
            if let latestInitialTail {
                topicStore.applyBindingTailState(
                    binding: &binding,
                    paneID: pane.id,
                    rawSignature: latestInitialTail.rawSignature,
                    segmentIndex: latestInitialTail.segmentIndex,
                    pendingPrompt: nil,
                    mentionOpenID: nil,
                    terminalText: latestInitialTail.terminalText
                )
            }
            topicStore.paneStates[pane.id, default: FeishuPaneState()].streamBuffer = buffer
            topicStore.paneStates[pane.id, default: FeishuPaneState()].lastPatchTime = Date()
            recordSyncedRevisionAndScheduleCatchUp(
                for: pane.id,
                revision: syncedRevision,
                initialTrackAFile: initialTrackAFile,
                trackAReadFailed: trackAReadFailed,
                deferredForRateLimit: false,
                incompleteSliceBacklog: segments.count > Self.maxNewRepliesPerTick,
                sendFailed: false,
                effectiveState: effectiveState,
                didCompleteTurnViaHookOrOSC: false,
                transcriptStillStreaming: false
            )
            topicStore.setBinding(binding, for: pane.id)
            ensureTickTimer()
            topicStore.persistBindings(immediate: true)
            if CodingAgent.detect(programName: paneProgramName) == .codex
                || CodingAgent.detect(text: binding.agentName) == .codex {
                let tab = model.tabs.first { $0.paneIDs.contains(pane.id) }
                let tabTitle = tab?.label ?? (pane.title.isEmpty ? model.workspaceName : pane.title)
                env.onCodexPendingUserInput(pane, binding, activeTranscript?.pendingUserInput, model.workspaceName, tabTitle)
            }
            return binding
        }

        return nil
    }

    // MARK: - Card Footer (Usage, Timing & Script Extensions)

    private func resolvedTurnElapsedSeconds(
        for binding: FeishuTopicBinding,
        paneID: UUID,
        isTurnCompleted: Bool,
        now: Date
    ) -> TimeInterval? {
        guard isTurnCompleted else { return nil }
        if let startedAt = binding.pendingTurnStartedAt ?? binding.pendingTurnSentAt {
            let endedAt = topicStore.paneStates[paneID]?.hookTurnEndedAt ?? now
            let delta = max(0, endedAt.timeIntervalSince(startedAt))
            if delta >= 0.1 {
                return delta
            }
        }
        return topicStore.paneStates[paneID]?.lastCompletedTurnElapsedSeconds
    }

    private static func rawSessionID(from sessionKey: String?) -> String {
        guard let trimmed = sessionKey?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return ""
        }
        if let colon = trimmed.firstIndex(of: ":") {
            return String(trimmed[trimmed.index(after: colon)...])
        }
        return trimmed
    }

    private func resolvedStatuslineDirectory() -> URL? {
        if let statuslineDirectoryOverride {
            return statuslineDirectoryOverride
        }
        if NSClassFromString("XCTestCase") != nil {
            return nil
        }
        let launchStateDir = try? FugueStateDirectory.launchRawPath(
            arguments: CommandLine.arguments,
            environment: ProcessInfo.processInfo.environment,
            infoDictionary: Bundle.main.infoDictionary
        )
        let stateDir = launchStateDir.flatMap { try? FugueStateDirectory.resolve(rawPath: $0, create: false) }
        return AgentStatuslineStore.defaultDirectory(stateDir: stateDir)
    }

    func clearStatuslineSnapshot(for paneID: UUID, removeDirectory: Bool) {
        guard let dir = resolvedStatuslineDirectory() else { return }
        let key = paneID.uuidString.lowercased()
        statuslineCache.invalidate(paneKey: key, baseDirectory: dir)
        AgentStatuslineStore.remove(paneKey: key, baseDirectory: dir, removeDirectory: removeDirectory)
    }

    private func loadFreshStatuslineSnapshot(
        for pane: TerminalPane,
        agent: CodingAgent?,
        now: Date
    ) -> AgentStatuslineSnapshot? {
        guard agent == .claude || agent == .agy else { return nil }
        if let statuslineSnapshotProvider {
            return statuslineSnapshotProvider(pane)
        }
        guard let dir = resolvedStatuslineDirectory() else { return nil }
        let nowMs = Int64((now.timeIntervalSince1970 * 1000.0).rounded())
        return statuslineCache.readFresh(
            paneKey: pane.id.uuidString.lowercased(),
            baseDirectory: dir,
            nowMs: nowMs
        )
    }

    /// Merges a fresh local Claude Code / Antigravity `statusLine` snapshot into transcript usage
    /// without making any network calls. Guards against cross-agent, cross-session, and cross-model drift.
    static func mergeUsage(
        _ base: AgentUsageSnapshot?,
        withStatusline snapshot: AgentStatuslineSnapshot?,
        agent: CodingAgent?,
        activeSessionID: String,
        now: Date
    ) -> AgentUsageSnapshot? {
        guard let snapshot, let agent, (agent == .claude || agent == .agy) else {
            return base
        }
        if let snapshotAgent = snapshot.agent?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !snapshotAgent.isEmpty,
           snapshotAgent != agent.rawValue {
            return base
        }
        if let snapSessionID = snapshot.sessionID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !snapSessionID.isEmpty,
           !activeSessionID.isEmpty,
           snapSessionID != activeSessionID {
            return base
        }
        guard AgentStatuslineSnapshot.isModelCompatible(
            agent: agent.rawValue,
            snapshotModel: snapshot.model,
            snapshotDisplayName: snapshot.modelDisplayName,
            expectedModel: base?.model
        ) else {
            return base
        }

        let nowMs = Int64((now.timeIntervalSince1970 * 1000.0).rounded())
        guard snapshot.timestampMs >= nowMs - AgentStatuslineSnapshot.staleTTLMs else {
            return base
        }
        let fresh = snapshot.pruningExpiredWindows(nowMs: nowMs)

        var merged = base ?? AgentUsageSnapshot()
        if merged.model?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
            merged.model = fresh.model ?? fresh.modelDisplayName
        }
        if let ctxPct = fresh.contextPercent {
            merged.reportedContextPercent = max(0, min(100, Int(ctxPct.rounded())))
        }
        if let ctxWindow = fresh.contextWindowTokens, ctxWindow > 0 {
            merged.contextWindowTokens = ctxWindow
        }
        if merged.quotaWindows.isEmpty {
            if let five = fresh.fiveHour {
                merged.quotaWindows.append(AgentQuotaWindow(
                    windowMinutes: five.windowMinutes,
                    usedPercent: max(0, min(100, Int(five.usedPercent.rounded()))),
                    resetsAt: five.resetsAtDate
                ))
            }
            if let seven = fresh.sevenDay {
                merged.quotaWindows.append(AgentQuotaWindow(
                    windowMinutes: seven.windowMinutes,
                    usedPercent: max(0, min(100, Int(seven.usedPercent.rounded()))),
                    resetsAt: seven.resetsAtDate
                ))
            }
        }
        return merged.isEmpty ? nil : merged
    }

    private func resolveCardFooter(
        pane: TerminalPane,
        workspaceName: String,
        agentName: String,
        sessionKey: String?,
        isFinalTurnCard: Bool,
        isTurnCompleted: Bool,
        elapsedSeconds: TimeInterval?,
        preferences: FeishuBridgePreferences,
        now: Date
    ) -> String? {
        guard isFinalTurnCard else { return nil }
        let rawSessionID = Self.rawSessionID(from: sessionKey)
        let detectedAgent = CodingAgent.detect(programName: pane.programName) ?? CodingAgent.detect(text: agentName)
        let statuslineSnapshot = loadFreshStatuslineSnapshot(for: pane, agent: detectedAgent, now: now)
        let usage = Self.mergeUsage(
            topicStore.paneStates[pane.id]?.latestUsage,
            withStatusline: statuslineSnapshot,
            agent: detectedAgent,
            activeSessionID: rawSessionID,
            now: now
        )
        let effectiveElapsed = isTurnCompleted ? (elapsedSeconds ?? usage?.turnDurationSeconds) : nil
        let extConfig = FeishuCardFooterExtensionConfig(
            command: preferences.cardFooterExtensionCommand,
            refreshSeconds: preferences.cardFooterExtensionRefreshSeconds
        )
        let extSegments: [String]
        if let extConfig {
            let paneID = pane.id
            let ctx = FeishuCardFooterContext(
                appID: preferences.trimmedAppID,
                agentName: agentName,
                workspaceName: workspaceName,
                workingDirectory: pane.cwd,
                sessionID: rawSessionID,
                model: usage?.model.map(FeishuCardFooterFormatter.compactModelName) ?? "",
                contextPercent: usage?.contextPercent,
                elapsedSeconds: effectiveElapsed
            )
            extSegments = cardFooterCache.cachedSegments(config: extConfig, context: ctx) { [weak self] in
                self?.syncPane(paneID, force: true)
            }
        } else {
            extSegments = []
        }
        return FeishuCardFooterFormatter.buildFooter(
            usage: usage,
            elapsedSeconds: effectiveElapsed,
            showReplyTiming: isTurnCompleted,
            extensionSegments: extSegments,
            now: now
        )
    }

    // MARK: - Turn Completion Mentions, Hooks & Typing Reactions

    func pendingTurnCompletionMentionOpenID(
        for binding: FeishuTopicBinding,
        effectiveState: FeishuAgentActivityState
    ) -> String? {
        // While an interactive Ask Card is active for this pane, the Ask Card itself owns the
        // `@mention` at the bottom of the chat; suppress turn-completion mention and repost on
        // the streaming segment card so it never buries the Ask Card or consumes the turn's
        // completion tracking before the agent finishes after the answer.
        if env.hasActiveAsk(binding.paneID) {
            return nil
        }
        guard let rawTarget = binding.pendingCompletionNotifyOpenID,
              let validTarget = FeishuStreamingCardBuilder.sanitizedMentionOpenID(rawTarget),
              effectiveState != .working,
              effectiveState != .exited,
              !binding.rootMessageID.isEmpty,
              (binding.hasObservedTurnWorkingOrOutput == true
               || effectiveState == .done
               || effectiveState == .blocked
               || effectiveState == .error) else {
            return nil
        }
        return validTarget
    }

    func consumeTurnCompletionMentionTracking(
        binding: inout FeishuTopicBinding,
        paneID: UUID,
        completedCardID: String? = nil,
        activityState: FeishuAgentActivityState? = nil
    ) {
        binding.pendingCompletionNotifyOpenID = nil
        binding.pendingCompletionIsLocalTurn = nil
        binding.pendingTurnStartedAt = nil
        binding.hasObservedTurnWorkingOrOutput = nil
        topicStore.paneStates[paneID]?.lastTurnOutputAt = nil
        topicStore.paneStates[paneID]?.observedOSCWorking = nil
        clearTurnAcknowledgement(for: paneID)
        topicStore.paneStates[paneID]?.hookTurnEndedAt = nil
        topicStore.paneStates[paneID]?.didSplitAfterProactiveSendInCurrentTurn = false
        if let completedCardID, !completedCardID.isEmpty, activityState != .blocked {
            topicStore.paneStates[paneID, default: FeishuPaneState()].lastCompletedTailCardID = completedCardID
        }
    }

    /// Seals and retires any active streaming segment card(s) sitting above messages just posted
    /// into the pane's bound conversation by `fugue feishu send`. Pre-send progress stays in place
    /// above the proactive deliverable (never recalled and moved after it by `repostFinishedTurnCard`),
    /// and any subsequent output opens a fresh card below the proactive message(s).
    ///
    /// Caller holds the per-pane lock when available.
    func sealStreamAfterProactiveSend(
        paneID: UUID,
        sentMessageIDs: [String]
    ) async {
        guard var binding = topicStore.binding(for: paneID) else { return }
        let originalRootID = binding.rootMessageID
        for msgID in sentMessageIDs where !msgID.isEmpty {
            binding.appendHistoricalCardID(msgID)
        }

        let prefs = env.preferences()
        let located = locatePane(paneID)
        let liveModel = located?.0
        let livePane = located?.1

        guard var buffer = topicStore.paneStates[paneID]?.streamBuffer else {
            if !binding.streamingMessageID.isEmpty && !binding.isKnownRootMessageID(binding.streamingMessageID) {
                binding.streamingMessageID = ""
            }
            topicStore.paneStates[paneID, default: FeishuPaneState()].didSplitAfterProactiveSendInCurrentTurn = true
            topicStore.paneStates[paneID]?.lastCompletedTailCardID = nil
            topicStore.paneStates[paneID]?.lastSyncedSnapshot = nil
            topicStore.setBinding(binding, for: paneID)
            topicStore.persistBindings(immediate: true)
            return
        }

        if buffer.segmentCardIDs.isEmpty {
            if !binding.streamingMessageID.isEmpty && !binding.isKnownRootMessageID(binding.streamingMessageID) {
                binding.streamingMessageID = ""
            }
            topicStore.paneStates[paneID, default: FeishuPaneState()].didSplitAfterProactiveSendInCurrentTurn = true
            topicStore.paneStates[paneID]?.lastCompletedTailCardID = nil
            topicStore.paneStates[paneID]?.lastSyncedSnapshot = nil
            topicStore.setBinding(binding, for: paneID)
            topicStore.persistBindings(immediate: true)
            return
        }

        let cleanLines = livePane.map { captureCleanedTerminalLines(from: $0) } ?? buffer.lastScreenLines
        let tailCardID = buffer.segmentCardIDs.last
        let tailParsed = tailCardID.flatMap { buffer.lastSentPayloadByCardID[$0] }
            .flatMap(FeishuTopicStore.parseSegmentPayloadSignature)
        let tailMention = tailParsed?.mentionOpenID
            ?? (tailCardID == binding.streamingMessageID ? binding.lastMentionOpenID : nil)
        let isAlreadyCompletedPriorTurnCard = binding.pendingCompletionNotifyOpenID == nil
            && binding.pendingTurnPrompt == nil
            && binding.pendingTurnSentAt == nil
            && binding.activityState != .working
            && binding.activityState != .blocked
            && (tailMention != nil || (tailCardID != nil && topicStore.paneStates[paneID]?.lastCompletedTailCardID == tailCardID))

        if isAlreadyCompletedPriorTurnCard {
            // The card above the proactive message already belongs to a completed prior turn
            // (for example before a background `<task-notification>` woke the agent up and it ran
            // `fugue feishu send` before any sync tick). Leave the prior turn's card untouched and
            // rebaseline so post-send output opens a fresh card after the proactive message(s).
            buffer.rebaselineToCurrentHistory(cleanLines: cleanLines)
        } else {
            let tab = liveModel?.tabs.first { $0.paneIDs.contains(paneID) }
            let tabTitle = tab?.label
                ?? (livePane.flatMap { $0.title.isEmpty ? nil : $0.title })
                ?? binding.tabTitle
            let displayPath = livePane.map { $0.displayPath.isEmpty ? $0.cwd : $0.displayPath } ?? binding.displayPath
            let agentName = livePane.map { Self.resolveAgentDisplayName(for: $0, preserving: binding.agentName) } ?? binding.agentName
            let blockID = binding.blockID
            let allowInbound = prefs.allowInboundControl
            let displayOptions = prefs.outputDisplayOptions

            let rawDeltaLines = buffer.ingest(cleanLines: cleanLines)
            let deltaLines = Self.stripLeadingShellLaunchEcho(
                from: rawDeltaLines,
                launchCommand: binding.turnLaunchCommand
            )
            let waitingForFirstAgentOutput = Self.isEchoedPromptOnly(
                deltaLines: deltaLines,
                pendingPrompt: binding.pendingTurnPrompt
            )
            let classifiedSegments: [FeishuClassifiedSegment]
            if waitingForFirstAgentOutput || deltaLines.isEmpty {
                classifiedSegments = []
            } else {
                classifiedSegments = FeishuOutputClassifier.segmentClassifiedForFeishuCards(
                    lines: deltaLines,
                    displayOptions: displayOptions
                )
            }

            if !classifiedSegments.isEmpty {
                let flushedCount = min(buffer.segmentCardIDs.count, classifiedSegments.count)
                for idx in 0..<buffer.segmentCardIDs.count {
                    let cardID = buffer.segmentCardIDs[idx]
                    guard !buffer.sealedCardIDs.contains(cardID),
                          !binding.isKnownRootMessageID(cardID) else {
                        continue
                    }
                    let segNumber = buffer.compactedSegmentCount + idx + 1
                    let prevParsed = buffer.lastSentPayloadByCardID[cardID]
                        .flatMap(FeishuTopicStore.parseSegmentPayloadSignature)
                    let existingCardMention = prevParsed?.mentionOpenID
                        ?? (cardID == binding.streamingMessageID ? binding.lastMentionOpenID : nil)
                    let textToSeal: String
                    let visibleItems: [FeishuClassifiedCoalescedItem]?
                    let pendingToSeal: String?
                    if idx < flushedCount {
                        textToSeal = classifiedSegments[idx].text
                        visibleItems = classifiedSegments[idx].visibleItems
                        pendingToSeal = nil
                    } else {
                        let prevText = prevParsed?.terminalText ?? ""
                        textToSeal = prevText
                        visibleItems = nil
                        pendingToSeal = prevText.isEmpty ? (prevParsed?.pendingPrompt ?? binding.pendingTurnPrompt) : nil
                    }
                    if let cardData = try? FeishuStreamingCardBuilder.buildTerminalSegmentCardData(
                        agentName: agentName,
                        tabTitle: tabTitle,
                        displayPath: displayPath,
                        activityState: .done,
                        terminalText: textToSeal,
                        segmentIndex: segNumber,
                        isSealed: true,
                        pendingPrompt: pendingToSeal,
                        blockID: blockID,
                        allowInboundControl: allowInbound,
                        mentionOpenID: existingCardMention,
                        preclassifiedVisibleItems: visibleItems,
                        displayOptions: displayOptions
                    ) {
                        do {
                            try await messaging.patchCard(
                                messageID: cardID,
                                cardData: cardData,
                                preferences: prefs
                            )
                        } catch {
                            FeishuBridgeLogger.sync.warning("Failed to seal pre-send card \(cardID, privacy: .public): \(error.localizedDescription, privacy: .public)")
                        }
                    }
                }
                if flushedCount == classifiedSegments.count {
                    buffer.rebaselineToCurrentHistory(cleanLines: cleanLines)
                } else {
                    let echoStripped = max(0, rawDeltaLines.count - deltaLines.count)
                    let nextOffset = classifiedSegments[flushedCount].slice.startLine
                    buffer.retireAllCardsAdvancingBaseline(
                        toDeltaOffset: nextOffset,
                        echoStrippedCount: echoStripped,
                        deltaLines: deltaLines
                    )
                }
            } else {
                for (idx, cardID) in buffer.segmentCardIDs.enumerated() {
                    guard !buffer.sealedCardIDs.contains(cardID),
                          !binding.isKnownRootMessageID(cardID) else {
                        continue
                    }
                    let segNumber = buffer.compactedSegmentCount + idx + 1
                    let prevParsed = buffer.lastSentPayloadByCardID[cardID]
                        .flatMap(FeishuTopicStore.parseSegmentPayloadSignature)
                    let prevText = prevParsed?.terminalText ?? ""
                    let existingCardMention = prevParsed?.mentionOpenID
                        ?? (cardID == binding.streamingMessageID ? binding.lastMentionOpenID : nil)
                    let pendingToSeal = prevText.isEmpty
                        ? (prevParsed?.pendingPrompt ?? binding.pendingTurnPrompt)
                        : nil
                    if let cardData = try? FeishuStreamingCardBuilder.buildTerminalSegmentCardData(
                        agentName: agentName,
                        tabTitle: tabTitle,
                        displayPath: displayPath,
                        activityState: .done,
                        terminalText: prevText,
                        segmentIndex: segNumber,
                        isSealed: true,
                        pendingPrompt: pendingToSeal,
                        blockID: blockID,
                        allowInboundControl: allowInbound,
                        mentionOpenID: existingCardMention,
                        displayOptions: displayOptions
                    ) {
                        do {
                            try await messaging.patchCard(
                                messageID: cardID,
                                cardData: cardData,
                                preferences: prefs
                            )
                        } catch {
                            FeishuBridgeLogger.sync.warning("Failed to seal pre-send card \(cardID, privacy: .public): \(error.localizedDescription, privacy: .public)")
                        }
                    }
                }
                buffer.retireAllCardsKeepingBaseline()
            }
            binding.pendingTurnPrompt = nil
            binding.pendingTurnSentAt = nil
        }

        guard topicStore.binding(for: paneID)?.rootMessageID == originalRootID else { return }
        binding.streamingMessageID = ""
        binding.lastUpdatedAt = Date()
        topicStore.paneStates[paneID, default: FeishuPaneState()].streamBuffer = buffer
        topicStore.paneStates[paneID, default: FeishuPaneState()].lastObservedTurnText = ""
        topicStore.paneStates[paneID, default: FeishuPaneState()].didSplitAfterProactiveSendInCurrentTurn = true
        topicStore.paneStates[paneID]?.lastCompletedTailCardID = nil
        topicStore.paneStates[paneID]?.lastSyncedSnapshot = nil
        topicStore.paneStates[paneID]?.lastPatchTime = Date()
        topicStore.setBinding(binding, for: paneID)
        topicStore.persistBindings(immediate: true)
    }

    private func removeSessionKeyFromRecentlyCleared(_ key: String, paneID: UUID) {
        guard !key.isEmpty else { return }
        topicStore.paneStates[paneID]?.recentlyClearedSessionKeys.remove(key)
        if let colon = key.firstIndex(of: ":") {
            let rawID = String(key[key.index(after: colon)...])
            if !rawID.isEmpty {
                topicStore.paneStates[paneID]?.recentlyClearedSessionKeys.remove(rawID)
            }
        }
    }

    /// Returns true when a `Stop` hook belongs to an aborted/cleared session rather than the active
    /// post-clear turn:
    /// - If `sessionID` is provided on the hook event: rejects deterministically when it matches
    ///   `clearedSessionSuppression` or `recentlyClearedSessionKeys`, OR conflicts with the live
    ///   `activeAgentSessionKey` / `binding.agentSessionKey` — even if the new turn is already
    ///   streaming or has an active Ask question.
    /// - If `sessionID` is omitted (legacy hook): rejects while `clearedSessionSuppression != nil`
    ///   or `awaitingPostClearTurnOutput == true` until genuine substantive post-clear output
    ///   renders (`hasObservedPostClearContentOutput == true`).
    func shouldIgnoreClearedStopHook(
        for paneID: UUID,
        agent: String = "",
        sessionID: String? = nil
    ) -> Bool {
        let state = topicStore.paneStates[paneID]
        let binding = topicStore.binding(for: paneID)
        if let rawID = sessionID?.trimmingCharacters(in: .whitespacesAndNewlines), !rawID.isEmpty {
            let detectedAgent = CodingAgent.detect(programName: agent)
                ?? binding.flatMap { CodingAgent.detect(text: $0.agentName) }
            let normalizedKey: String = {
                if rawID.contains(":") { return rawID }
                if let detectedAgent { return "\(detectedAgent.rawValue):\(rawID)" }
                return rawID
            }()
            if let suppression = state?.clearedSessionSuppression,
               suppression.suppresses(sessionKey: normalizedKey) || suppression.suppresses(sessionKey: rawID) {
                return true
            }
            if let clearedKeys = state?.recentlyClearedSessionKeys,
               clearedKeys.contains(normalizedKey) || clearedKeys.contains(rawID) {
                return true
            }
            if let activeKey = state?.activeAgentSessionKey ?? binding?.agentSessionKey,
               !activeKey.isEmpty,
               activeKey != normalizedKey {
                let activeRawID = activeKey.split(separator: ":", maxSplits: 1).last.map(String.init) ?? activeKey
                if activeRawID != rawID {
                    return true
                }
            }
        }
        guard state?.clearedSessionSuppression != nil
            || state?.awaitingPostClearTurnOutput == true else {
            return false
        }
        return state?.hasObservedPostClearContentOutput != true
    }

    /// True when an incoming `agent_hook` belongs to a different coding agent than the one actively
    /// owning `paneID` (for example, a child `agy -p` or `codex exec` launched inside Claude Code's
    /// Bash tool inheriting `FUGUE_PANE`).
    func mismatchesActivePaneAgent(
        hookAgent: String,
        paneID: UUID,
        normalizedEvent: String
    ) -> Bool {
        guard let incoming = CodingAgent.parse(hookAgent) else { return false }
        let locatedPane = locatePane(paneID)?.1
        if let pane = locatedPane,
           let liveProgram = CodingAgent.detect(programName: pane.programName),
           liveProgram != incoming {
            return true
        }
        let activeKey = topicStore.paneStates[paneID]?.activeAgentSessionKey
            ?? topicStore.binding(for: paneID)?.agentSessionKey
        if let activeKey,
           let colon = activeKey.firstIndex(of: ":"),
           let activeAgent = CodingAgent.parse(String(activeKey[..<colon])),
           activeAgent != incoming {
            if normalizedEvent == "stop" {
                return true
            }
            if normalizedEvent == "sessionstart",
               let pane = locatedPane,
               Self.isAgentRunningInForeground(pane) {
                return true
            }
        }
        return false
    }

    @discardableResult
    func handleAgentHook(
        paneID: UUID,
        agent: String,
        event: String,
        source: String? = nil,
        sessionID: String? = nil
    ) -> Bool {
        guard env.preferences().enabled, !env.serverStreamsTopics() else { return false }
        let normalized = event.lowercased().replacingOccurrences(of: "_", with: "")
        if normalized == "stop" {
            guard topicStore.binding(for: paneID) != nil else { return false }
            if mismatchesActivePaneAgent(hookAgent: agent, paneID: paneID, normalizedEvent: normalized) {
                return false
            }
            if shouldIgnoreClearedStopHook(for: paneID, agent: agent, sessionID: sessionID) {
                return false
            }
            topicStore.paneStates[paneID, default: FeishuPaneState()].hookTurnEndedAt = Date()
            syncPane(paneID, force: true)
            return true
        }
        if normalized == "sessionstart" {
            guard topicStore.binding(for: paneID) != nil else { return false }
            if mismatchesActivePaneAgent(hookAgent: agent, paneID: paneID, normalizedEvent: normalized) {
                return false
            }
            env.onAgentSessionStartHook(paneID, agent, source, sessionID)
            return true
        }
        return false
    }

    func acknowledgeTurnPrompt(sourceMessageID: String?, paneID: UUID) {
        clearTurnAcknowledgement(for: paneID)
        guard let messageID = sourceMessageID?.trimmingCharacters(in: .whitespacesAndNewlines), !messageID.isEmpty else {
            return
        }
        let prefs = env.preferences()
        topicStore.nextTurnAcknowledgementGeneration &+= 1
        let generation = topicStore.nextTurnAcknowledgementGeneration
        topicStore.paneStates[paneID, default: FeishuPaneState()].turnAcknowledgementGeneration = generation
        Task { [weak self, messaging] in
            guard let reactionID = await messaging.addReaction(
                messageID: messageID,
                emojiType: Self.turnInProgressReaction,
                preferences: prefs
            ) else {
                return
            }
            guard let self, self.topicStore.paneStates[paneID]?.turnAcknowledgementGeneration == generation else {
                _ = await messaging.removeReaction(messageID: messageID, reactionID: reactionID, preferences: prefs)
                return
            }
            self.topicStore.paneStates[paneID, default: FeishuPaneState()].turnAcknowledgement = (messageID, reactionID)
        }
    }

    func clearTurnAcknowledgement(for paneID: UUID) {
        topicStore.paneStates[paneID]?.turnAcknowledgementGeneration = nil
        guard let acknowledgement = topicStore.paneStates[paneID]?.turnAcknowledgement else { return }
        topicStore.paneStates[paneID]?.turnAcknowledgement = nil
        let prefs = env.preferences()
        Task { [messaging] in
            _ = await messaging.removeReaction(
                messageID: acknowledgement.messageID,
                reactionID: acknowledgement.reactionID,
                preferences: prefs
            )
        }
    }

    func scheduleIdleCompletionSettleSync(for paneID: UUID, delay: TimeInterval) {
        let nextGen = (topicStore.paneStates[paneID]?.scheduledIdleSettleGeneration ?? 0) &+ 1
        topicStore.paneStates[paneID, default: FeishuPaneState()].scheduledIdleSettleGeneration = nextGen
        let clampedDelay = max(0.05, delay)
        DispatchQueue.main.asyncAfter(deadline: .now() + clampedDelay) { [weak self] in
            guard let self, self.topicStore.paneStates[paneID]?.scheduledIdleSettleGeneration == nextGen else { return }
            self.syncPane(paneID, force: true)
        }
    }

    /// Returns the live on-disk `(path, fileStamp)` of the pane's currently tracked Track A file.
    nonisolated static func liveTrackAFileState(
        for paneState: FeishuPaneState?
    ) -> (path: String, stamp: AgentTranscriptFileStamp?)? {
        guard let location = paneState?.lastSessionLocation?.location else { return nil }
        return (location.url.path, AgentTranscriptTailReader.fileStamp(for: location))
    }

    /// True when the pane's tracked Track A file changed on disk since `snapshot` was recorded.
    nonisolated static func hasTrackAFileChanged(
        since snapshot: FeishuSyncedPaneRevision,
        paneState: FeishuPaneState?
    ) -> Bool {
        if let live = liveTrackAFileState(for: paneState) {
            return snapshot.trackAFilePath != live.path || snapshot.trackAFileStamp != live.stamp
        }
        return snapshot.trackAFilePath != nil
    }

    private func recordSyncedRevisionAndScheduleCatchUp(
        for paneID: UUID,
        revision: FeishuSyncedPaneRevision,
        initialTrackAFile: (path: String, stamp: AgentTranscriptFileStamp?)?,
        trackAReadFailed: Bool,
        deferredForRateLimit: Bool,
        incompleteSliceBacklog: Bool,
        sendFailed: Bool,
        effectiveState: FeishuAgentActivityState,
        didCompleteTurnViaHookOrOSC: Bool,
        transcriptStillStreaming: Bool
    ) {
        if deferredForRateLimit || incompleteSliceBacklog || sendFailed || trackAReadFailed {
            topicStore.paneStates[paneID]?.lastSyncedSnapshot = nil
            if deferredForRateLimit && !sendFailed && effectiveState != .working {
                scheduleDeferredRateLimitSync(for: paneID)
            }
        } else {
            let live = Self.liveTrackAFileState(for: topicStore.paneStates[paneID])
            let changedSinceRevision = Self.hasTrackAFileChanged(since: revision, paneState: topicStore.paneStates[paneID])
            let changedDuringSync = live?.path != initialTrackAFile?.path || live?.stamp != initialTrackAFile?.stamp
            if changedSinceRevision && !changedDuringSync {
                // Reader fell back to an older cached stamp (e.g. transient SQLITE_BUSY) while disk
                // did not advance mid-sync: clear snapshot for next-tick retry instead of zero-delay spinning.
                topicStore.paneStates[paneID]?.lastSyncedSnapshot = nil
            } else {
                topicStore.paneStates[paneID, default: FeishuPaneState()].lastSyncedSnapshot = revision
                if changedSinceRevision {
                    let existingForce = topicStore.paneStates[paneID]?.queuedSyncForce ?? false
                    topicStore.paneStates[paneID, default: FeishuPaneState()].queuedSyncForce = existingForce
                }
            }
        }

        // Independent of mid-HTTP file changes (e.g. a `hook_progress` line written before the final
        // assistant reply): always schedule one post-completion recheck when a turn finished via
        // Stop hook or OSC done. If no Track A file was discovered yet on a real pane, force one
        // probe so a brand-new JSONL created just after Stop is still picked up in the background.
        if didCompleteTurnViaHookOrOSC && !sendFailed && postCompletionRecheckDelay > 0 {
            let needsInitialProbe = (revision.trackAFilePath == nil && terminalCaptureProvider == nil)
            if revision.trackAFilePath != nil || transcriptStillStreaming || needsInitialProbe {
                schedulePostCompletionRecheck(
                    for: paneID,
                    delay: postCompletionRecheckDelay,
                    force: needsInitialProbe
                )
            }
        }
    }

    /// Schedules a lightweight check after a `Stop` hook or OSC `done` turn completion
    /// so a Track A transcript file flushed tens or hundreds of milliseconds later still lands in
    /// Feishu even on an unselected background tab with zero subsequent PTY bytes.
    func schedulePostCompletionRecheck(for paneID: UUID, delay: TimeInterval, force: Bool = false) {
        let nextGen = (topicStore.paneStates[paneID]?.scheduledPostCompletionRecheckGeneration ?? 0) &+ 1
        topicStore.paneStates[paneID, default: FeishuPaneState()].scheduledPostCompletionRecheckGeneration = nextGen
        let clampedDelay = max(0.02, delay)
        DispatchQueue.main.asyncAfter(deadline: .now() + clampedDelay) { [weak self] in
            guard let self,
                  self.topicStore.paneStates[paneID]?.scheduledPostCompletionRecheckGeneration == nextGen,
                  self.env.preferences().enabled,
                  self.topicStore.binding(for: paneID) != nil else {
                return
            }
            self.syncPane(paneID, force: force)
        }
    }

    /// Schedules a prompt non-forced follow-up once `minPatchInterval` expires so a rate-limited
    /// post-completion patch never waits on an idle-backed-off tick timer.
    func scheduleDeferredRateLimitSync(for paneID: UUID) {
        let nextGen = (topicStore.paneStates[paneID]?.scheduledRateLimitRetryGeneration ?? 0) &+ 1
        topicStore.paneStates[paneID, default: FeishuPaneState()].scheduledRateLimitRetryGeneration = nextGen
        let remaining: TimeInterval
        if let lastPatch = topicStore.paneStates[paneID]?.lastPatchTime {
            remaining = max(0.05, minPatchInterval - Date().timeIntervalSince(lastPatch) + 0.05)
        } else {
            remaining = max(0.05, minPatchInterval)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + remaining) { [weak self] in
            guard let self,
                  self.topicStore.paneStates[paneID]?.scheduledRateLimitRetryGeneration == nextGen,
                  self.env.preferences().enabled,
                  self.topicStore.binding(for: paneID) != nil else {
                return
            }
            self.syncPane(paneID, force: false)
        }
    }

    /// Bounded wait for any currently in-flight sync on `paneID` to release `inFlightPanes`.
    func waitForInFlightSyncBeforeAskCard(paneID: UUID, timeoutSeconds: TimeInterval = 2.5) async {
        let deadline = Date().addingTimeInterval(max(0.05, timeoutSeconds))
        while topicStore.inFlightPanes.contains(paneID) && Date() < deadline {
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
    }

    /// Flushes any pending pre-question streaming content in place before an out-of-band Hook Ask
    /// Card (`PreToolUse`) is posted, ensuring the Ask Card always lands below the pre-question card.
    func flushBeforeAskCard(paneID: UUID, waitTimeoutSeconds: TimeInterval = 2.5) async {
        await waitForInFlightSyncBeforeAskCard(paneID: paneID, timeoutSeconds: waitTimeoutSeconds)
        guard !topicStore.inFlightPanes.contains(paneID),
              topicStore.binding(for: paneID) != nil,
              let (model, pane) = locatePane(paneID),
              !pane.isClosed,
              pane.exited == nil else {
            return
        }
        topicStore.paneStates[paneID]?.queuedSyncForce = nil
        _ = try? await syncPaneInternal(
            pane: pane,
            in: model,
            force: true,
            allowCreateTopic: false
        )
    }

    func replyCardInThreadWithRetry(rootMessageID: String, cardData: Data) async -> String? {
        await withSendRetries(label: "replyCardInThread") { prefs in
            try await self.messaging.replyCardInThread(
                rootMessageID: rootMessageID,
                cardData: cardData,
                preferences: prefs
            )
        }
    }

    private func withSendRetries(
        label: StaticString,
        _ send: (FeishuBridgePreferences) async throws -> String
    ) async -> String? {
        let retryDelaysNs: [UInt64] = [0, 300_000_000, 700_000_000]
        var lastError: Error?
        let prefs = env.preferences()
        for delayNs in retryDelaysNs {
            if delayNs > 0 {
                try? await Task.sleep(nanoseconds: delayNs)
            }
            do {
                return try await send(prefs)
            } catch {
                lastError = error
            }
        }
        if let lastError {
            FeishuBridgeLogger.sync.warning("\(label, privacy: .public) exhausted retries: \(lastError.localizedDescription, privacy: .public)")
        }
        return nil
    }

    // MARK: - Flat Group Bindings

    /// The flat group `paneID` is bound to, while the flat group layout is on.
    func activeGroupBinding(forPane paneID: UUID) -> FeishuGroupBinding? {
        guard env.preferences().isGroupFlatChatEnabled else { return nil }
        return topicStore.groupBinding(forPane: paneID)
    }

    /// The conversation auto-synced panes publish to.
    func defaultTarget(_ prefs: FeishuBridgePreferences) -> (chatID: String?, chatType: String) {
        let chatID = prefs.effectiveReceiveIDType == .chatID ? prefs.trimmedTargetID : nil
        let chatType = (prefs.effectiveReceiveIDType == .openID || env.boundChatMode() == "p2p") ? "p2p" : "group"
        return (chatID, chatType)
    }

    /// Whether the watchdog has panes to discover: auto-sync is on, a flat group waits for its tab,
    /// or a pane routed from the CLI waits for its agent.
    func discoversPanes(_ prefs: FeishuBridgePreferences) -> Bool {
        prefs.autoBindAgentPanes
            || (prefs.isGroupFlatChatEnabled && !topicStore.groupBindings.isEmpty)
            || !topicStore.paneRoutes.isEmpty
    }

    /// Whether Fugue may publish a Feishu root for `paneID`: the pane already streams; it is bound
    /// to a flat group or routed to a group and an agent runs in it; or auto-sync is on and the
    /// default target hosts topics. A pane bound to a flat group never auto-syncs anywhere else,
    /// and a flat group target only shows the tab bound to it.
    func mayCreateTopic(for paneID: UUID) -> Bool {
        if topicStore.binding(for: paneID) != nil { return true }
        if env.isSilentScheduledPane(paneID) { return false }
        if env.isServerOwnedPane(paneID) { return false }
        if activeGroupBinding(forPane: paneID) != nil || topicStore.paneRoute(forPane: paneID) != nil {
            // A pane bound to a flat group, or routed to a group from the CLI, opens its topic there
            // whether or not auto-sync is on.
            guard let pane = locatePane(paneID)?.1 else { return false }
            return Self.isAgentRunningInForeground(pane)
        }
        let prefs = env.preferences()
        guard prefs.autoBindAgentPanes else { return false }
        let target = defaultTarget(prefs)
        return sessionLayout(forChatType: target.chatType, chatID: target.chatID) == .topic
    }

    /// Whether an agent holds the pane's foreground right now, by what Fugue observes itself: an
    /// agent status hook is active, the foreground program is an agent, or the foreground program
    /// is a script or an interpreter and a process it started is an agent. A tab label or a title
    /// naming an agent does not count, a title starting with Claude Code's `✳` included: a label
    /// outlives the agent, the program in the pane writes the title, and text sent to a pane that
    /// fails this check would reach a shell or whatever program runs there instead.
    static func isAgentRunningInForeground(_ pane: TerminalPane) -> Bool {
        guard !pane.isClosed, pane.exited == nil, pane.controlMetrics.pid > 0 else { return false }
        let hasActiveAgentHook = pane.statuses.values.contains { status in
            status.state != 0 && (matchesAgentHeading(status.app) || matchesAgentHeading(status.title))
        }
        if hasActiveAgentHook { return true }
        let program = ProgramIconCatalog.normalized(pane.programName)
        if interactiveShellNames.contains(program) {
            // The shell at its prompt, or a script that runs under the shell's name.
            return !pane.isForegroundInteractiveShell() && foregroundGroupRunsAgent(pane)
        }
        if isAgentProgramName(pane.programName) { return true }
        return !pane.isForegroundInteractiveShell() && foregroundGroupRunsAgent(pane)
    }

    /// Persists the canonical `FeishuLauncherAgent` onto the flat group bound to `paneID` (if any)
    /// so subsequent relaunches after exits or multiple restarts keep the tab's agent.
    func recordGroupBindingLastAgent(
        _ agentName: String?,
        sessionKey: String? = nil,
        forPane paneID: UUID
    ) {
        guard let group = topicStore.groupBinding(forPane: paneID) else { return }
        let launcher: FeishuLauncherAgent? = {
            if let agentName,
               let coding = CodingAgent.detect(text: agentName),
               let found = FeishuLauncherAgent(agent: coding) {
                return found
            }
            if let sessionKey,
               let rawPrefix = sessionKey.split(separator: ":", maxSplits: 1).first,
               let coding = CodingAgent(rawValue: String(rawPrefix)),
               let found = FeishuLauncherAgent(agent: coding) {
                return found
            }
            return nil
        }()
        guard let launcher, group.lastAgent != launcher.rawValue else { return }
        topicStore.updateGroupBinding(chatID: group.chatID) { binding in
            binding.lastAgent = launcher.rawValue
        }
    }

    /// Notes on the topic of the agent running in `pane`, and on its group, whether it was started
    /// with an account or config folder of its own. Read once per foreground job, off the main thread.
    func noteAgentSetup(of pane: TerminalPane) {
        let (pid, group) = (pane.controlMetrics.pid, pane.foregroundGroup)
        guard let job = TerminalPane.foregroundProcessGroupKey(pid: pid, foregroundGroup: group),
              topicStore.paneStates[pane.id]?.setupReadOfJob != job,
              let agent = CodingAgent.detect(text: topicStore.binding(for: pane.id)?.agentName ?? pane.programName),
              Self.isAgentRunningInForeground(pane) else { return }
        topicStore.paneStates[pane.id, default: FeishuPaneState()].setupReadOfJob = job
        let (paneID, serverSaysByHand) = (pane.id, pane.serverResumeByHandQuery())
        Task.detached(priority: .utility) { [weak self] in
            let entries = SessionRestoreSnapshot.Pane.snapshotProcessGroupArgv(pid: pid, foregroundGroup: group)
            let own = SessionRestoreSnapshot.Pane.ownSetup(of: agent, in: entries, serverSaysByHand: { serverSaysByHand(agent) })
            await self?.recordAgentSetup(own, ofJob: job, forPane: paneID)
        }
    }

    private func recordAgentSetup(_ own: Bool?, ofJob job: Int32, forPane paneID: UUID) {
        guard topicStore.paneStates[paneID]?.setupReadOfJob == job else { return }
        guard let own else {
            // Not known yet: the next look asks again.
            topicStore.paneStates[paneID]?.setupReadOfJob = nil
            return
        }
        if var binding = topicStore.binding(for: paneID), binding.agentOwnSetup != own {
            binding.agentOwnSetup = own
            topicStore.setBinding(binding, for: paneID)
            topicStore.persistBindings(immediate: true)
        }
        if let group = topicStore.groupBinding(forPane: paneID), group.agentOwnSetup != own {
            topicStore.updateGroupBinding(chatID: group.chatID) { $0.agentOwnSetup = own }
        }
    }

    /// Whether `binding` already streams into `chatID` with `layout`.
    static func binding(_ binding: FeishuTopicBinding?, streamsInto chatID: String, layout: FeishuSessionLayout) -> Bool {
        guard let binding else { return false }
        return binding.chatID(forRoot: binding.rootMessageID) == chatID && binding.activeLayout == layout
    }

    /// Points a revived binding at the root it may stream into, returning false when it has none so
    /// the caller publishes a fresh root instead. A pane bound to `group` streams into that group with
    /// `groupLayout`; a pane routed to `routedChatID` resumes only into a topic there; any other pane
    /// never resumes into a flat group — that group may be unbound or bound to another tab by now —
    /// and falls back to one of its topic roots.
    static func pointRevivedBinding(
        _ binding: inout FeishuTopicBinding,
        atGroup group: FeishuGroupBinding?,
        groupLayout: FeishuSessionLayout,
        routedChatID: String? = nil
    ) -> Bool {
        let snapshot = binding
        let wanted: (String) -> Bool
        if let group {
            wanted = { root in snapshot.chatID(forRoot: root) == group.chatID && snapshot.layout(forRoot: root) == groupLayout }
        } else if let routedChatID, !routedChatID.isEmpty {
            wanted = { root in snapshot.chatID(forRoot: root) == routedChatID && snapshot.layout(forRoot: root) == .topic }
        } else {
            wanted = { root in snapshot.layout(forRoot: root) == .topic }
        }
        if wanted(binding.rootMessageID) { return true }
        guard let root = binding.allRootMessageIDs.first(where: wanted) else { return false }
        let chatID = binding.chatID(forRoot: root)
        let chatType = binding.chatType(forRoot: root)
        binding.rootMessageID = root
        binding.chatID = chatID
        binding.chatType = chatType
        return true
    }

    /// Moves group bindings from panes of the previous run to the panes restored in their place,
    /// and returns the IDs of every live pane.
    @discardableResult
    func migrateRestoredGroupBindings(models: [WorkspaceModel]? = nil) -> Set<UUID> {
        var livePaneIDs = Set<UUID>()
        for model in models ?? env.models() where !model.isClosed {
            for pane in model.panes.values where !pane.isClosed {
                livePaneIDs.insert(pane.id)
                if let previousPaneID = pane.restoredFromPaneID {
                    topicStore.migrateGroupBinding(fromPaneID: previousPaneID, toPaneID: pane.id)
                    topicStore.migratePaneRoute(fromPaneID: previousPaneID, toPaneID: pane.id)
                }
            }
        }
        return livePaneIDs
    }

    /// Carries CLI routes over to panes restored from a previous run, and drops the routes of
    /// panes that have closed. A route never outlives its tab, so nothing is posted.
    func reconcilePaneRoutes(models: [WorkspaceModel]) {
        guard !topicStore.paneRoutes.isEmpty else { return }
        let livePaneIDs = migrateRestoredGroupBindings(models: models)
        // Before any window exists the panes may simply not be restored yet.
        guard !livePaneIDs.isEmpty else { return }
        for route in topicStore.prunePaneRoutes(keeping: livePaneIDs) {
            FeishuBridgeLogger.sync.notice("Dropped the Feishu route of closed pane \(route.paneID.uuidString, privacy: .public) to \(route.chatID, privacy: .public)")
        }
    }

    /// Carries group bindings over to panes restored from a previous run, and releases groups whose
    /// tab has closed, telling the group so.
    func reconcileGroupBindings(models: [WorkspaceModel]) async {
        guard !topicStore.groupBindings.isEmpty else { return }
        let livePaneIDs = migrateRestoredGroupBindings(models: models)
        // Before any window exists the panes may simply not be restored yet.
        guard !livePaneIDs.isEmpty else { return }
        let prefs = env.preferences()
        for group in topicStore.groupBindings.values where !livePaneIDs.contains(group.paneID) {
            topicStore.removeGroupBinding(chatID: group.chatID)
            guard prefs.isGroupFlatChatEnabled,
                  let notice = try? FeishuStreamingCardBuilder.buildLauncherStatusCardData(
                      title: "📌 \(L("Terminal Tab Closed"))",
                      tagText: L("Unbound"),
                      tagColor: "neutral",
                      bodyMarkdown: L("The terminal tab bound to this group has closed, so the group is no longer bound. Your next message starts a new session.")
                  ) else { continue }
            _ = try? await messaging.postCard(
                cardData: notice,
                preferences: prefs,
                receiveIDOverride: group.chatID,
                receiveIDTypeOverride: FeishuReceiveIDType.chatID.rawValue
            )
        }
        scheduleFlatGroupAutoRenames()
    }

    // MARK: - Flat Group Auto-Rename

    /// Feishu's limit on group names.
    static let maxGroupNameLength = 60
    /// The shortest gap between two renames of one group, and the wait after a failed attempt.
    static let groupRenameCooldown: TimeInterval = 30
    static let groupRenameRetryDelay: TimeInterval = 60
    /// How long a new session name must hold before the group takes it, so passing titles (an agent
    /// starting up, say) don't each rename the group and post a system message.
    static let groupNameStableFor: TimeInterval = 10
    /// Failed attempts after which a session name is given up until the next one.
    static let maxGroupRenameAttempts = 5

    private func isActiveClearPlaceholderTitle(_ title: String, forPaneID paneID: UUID) -> Bool {
        guard let (model, _) = locatePane(paneID) else { return false }
        if let tab = model.tabs.first(where: { $0.paneIDs.contains(paneID) }),
           let placeholder = tab.clearPlaceholder,
           placeholder.label == title {
            return true
        }
        let template = SessionClearTabNamingPreference.effectiveTemplate(model.preferencesStore.defaults)
        return SessionClearTabNaming.isPlaceholderLabel(title, template: template)
    }

    /// Marks a flat group bound to `paneID` to bypass the 10s stability wait for its current
    /// session display name (used after `/clear` or `/new` resets the tab label) and schedules an
    /// auto-rename pass immediately when flat-group auto-rename is enabled.
    func requestImmediateFlatGroupAutoRename(forPaneID paneID: UUID, now: Date = Date()) {
        guard env.preferences().isFlatGroupAutoRenameActive,
              let group = topicStore.groupBinding(forPane: paneID),
              group.autoRenameStopped != true,
              let binding = topicStore.binding(for: paneID),
              Self.binding(binding, streamsInto: group.chatID, layout: .flat) else {
            return
        }
        let name = FeishuTranscriptExtractor.truncateInline(
            FeishuStreamingCardBuilder.sessionDisplayName(
                tabTitle: binding.tabTitle,
                workspaceName: binding.workspaceName,
                agentName: binding.agentName,
                preserveExactTabTitle: isActiveClearPlaceholderTitle(binding.tabTitle, forPaneID: paneID)
            ),
            maxLength: Self.maxGroupNameLength
        )
        guard !name.isEmpty, name != group.observedSessionName else { return }
        immediateGroupRenameNames[group.chatID] = name
        scheduleFlatGroupAutoRenames(now: now)
    }

    /// Starts renaming each flat group whose session name has changed since auto-renaming last
    /// looked, the way topic cards follow it. The first look only records the session name and the
    /// group's current name; a group a member renamed in the meantime keeps its name for good.
    func scheduleFlatGroupAutoRenames(now: Date = Date()) {
        guard env.preferences().isFlatGroupAutoRenameActive else { return }
        for group in topicStore.groupBindings.values where group.autoRenameStopped != true {
            guard let binding = topicStore.binding(for: group.paneID),
                  Self.binding(binding, streamsInto: group.chatID, layout: .flat) else { continue }
            let name = FeishuTranscriptExtractor.truncateInline(
                FeishuStreamingCardBuilder.sessionDisplayName(
                    tabTitle: binding.tabTitle,
                    workspaceName: binding.workspaceName,
                    agentName: binding.agentName,
                    preserveExactTabTitle: isActiveClearPlaceholderTitle(binding.tabTitle, forPaneID: group.paneID)
                ),
                maxLength: Self.maxGroupNameLength
            )
            guard !name.isEmpty, name != group.observedSessionName else {
                groupNamePendingSince[group.chatID] = nil
                immediateGroupRenameNames[group.chatID] = nil
                continue
            }
            let isImmediate = immediateGroupRenameNames[group.chatID] == name
            if immediateGroupRenameNames[group.chatID] != nil && !isImmediate {
                immediateGroupRenameNames[group.chatID] = nil
            }
            if group.observedSessionName != nil && !isImmediate {
                // The clock for a new name runs during the cooldown too.
                if groupNamePendingSince[group.chatID]?.name != name {
                    groupNamePendingSince[group.chatID] = (name, now)
                }
                guard let since = groupNamePendingSince[group.chatID]?.since,
                      now.timeIntervalSince(since) >= Self.groupNameStableFor else { continue }
            }
            guard !groupRenamesInFlight.contains(group.chatID),
                  (groupRenameRetryAfter[group.chatID] ?? .distantPast) <= now else { continue }
            groupRenamesInFlight.insert(group.chatID)
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.followSessionName(name, in: group, immediate: isImmediate)
                self.groupRenamesInFlight.remove(group.chatID)
            }
        }
    }

    private func followSessionName(_ name: String, in group: FeishuGroupBinding, immediate: Bool = false) async {
        let prefs = env.preferences()
        func stillCurrent() -> FeishuGroupBinding? {
            guard env.preferences().isFlatGroupAutoRenameActive,
                  let current = topicStore.groupBinding(forChat: group.chatID),
                  current.paneID == group.paneID,
                  current.autoRenameStopped != true else { return nil }
            return current
        }
        do {
            let liveName = try await messaging.fetchChatName(chatID: group.chatID, preferences: prefs)
            guard let current = stillCurrent() else { return }
            if current.observedSessionName == nil {
                if !immediate {
                    // First look: remember what both names are now; later session names rename the group.
                    topicStore.updateGroupBinding(chatID: group.chatID) {
                        $0.observedSessionName = name
                        $0.expectedChatName = liveName
                        $0.chatName = liveName.isEmpty ? $0.chatName : liveName
                    }
                    return
                }
                if !current.chatName.isEmpty, liveName != current.chatName, liveName != name {
                    // A member renamed the group before the first auto-rename tick: stop following.
                    immediateGroupRenameNames[group.chatID] = nil
                    topicStore.updateGroupBinding(chatID: group.chatID) {
                        $0.autoRenameStopped = true
                        $0.chatName = liveName
                    }
                    FeishuBridgeLogger.sync.info("Group \(group.chatID, privacy: .public) was renamed in Feishu; no longer following its session name")
                    return
                }
            }
            if let expected = current.expectedChatName, liveName != expected, liveName != name {
                // A member renamed the group: their name stays and auto-renaming stops here.
                immediateGroupRenameNames[group.chatID] = nil
                topicStore.updateGroupBinding(chatID: group.chatID) {
                    $0.autoRenameStopped = true
                    $0.chatName = liveName
                }
                FeishuBridgeLogger.sync.info("Group \(group.chatID, privacy: .public) was renamed in Feishu; no longer following its session name")
                return
            }
            if liveName != name {
                try await messaging.updateChatName(chatID: group.chatID, name: name, preferences: prefs)
            }
            groupRenameFailures[group.chatID] = nil
            groupNamePendingSince[group.chatID] = nil
            if immediateGroupRenameNames[group.chatID] == name {
                immediateGroupRenameNames[group.chatID] = nil
            }
            guard stillCurrent() != nil else { return }
            topicStore.updateGroupBinding(chatID: group.chatID) {
                $0.observedSessionName = name
                $0.expectedChatName = name
                $0.chatName = name
            }
            groupRenameRetryAfter[group.chatID] = Date().addingTimeInterval(Self.groupRenameCooldown)
        } catch {
            guard Self.isPermanentGroupRenameFailure(error) else {
                let previous = groupRenameFailures[group.chatID]
                let attempts = (previous?.name == name ? previous?.count ?? 0 : 0) + 1
                groupRenameRetryAfter[group.chatID] = Date().addingTimeInterval(Self.groupRenameRetryDelay)
                guard attempts < Self.maxGroupRenameAttempts else {
                    // Give this name up; the next session name tries again.
                    groupRenameFailures[group.chatID] = nil
                    groupNamePendingSince[group.chatID] = nil
                    if immediateGroupRenameNames[group.chatID] == name {
                        immediateGroupRenameNames[group.chatID] = nil
                    }
                    if stillCurrent()?.observedSessionName != nil {
                        topicStore.updateGroupBinding(chatID: group.chatID) { $0.observedSessionName = name }
                    }
                    FeishuBridgeLogger.sync.warning("Gave up renaming group \(group.chatID, privacy: .public) after \(attempts) attempts: \(error.localizedDescription, privacy: .public)")
                    return
                }
                groupRenameFailures[group.chatID] = (name, attempts)
                FeishuBridgeLogger.sync.warning("Renaming group \(group.chatID, privacy: .public) failed; will retry: \(error.localizedDescription, privacy: .public)")
                return
            }
            immediateGroupRenameNames[group.chatID] = nil
            guard stillCurrent() != nil else { return }
            topicStore.updateGroupBinding(chatID: group.chatID) { $0.autoRenameStopped = true }
            FeishuBridgeLogger.sync.warning("The bot may not rename group \(group.chatID, privacy: .public): \(error.localizedDescription, privacy: .public)")
            guard let notice = try? FeishuStreamingCardBuilder.buildLauncherStatusCardData(
                title: "🏷 \(L("Cannot Rename This Group"))",
                tagText: L("Auto-Rename Off"),
                tagColor: "neutral",
                bodyMarkdown: L("The bot may not change this group's name, so it stops following the session name here. Give the app the im:chat:update and im:chat:operate_as_owner scopes in the Feishu console; for a group Fugue did not create, also let all members edit group info or make the bot a group admin.")
            ) else { return }
            _ = try? await messaging.postCard(
                cardData: notice,
                preferences: prefs,
                receiveIDOverride: group.chatID,
                receiveIDTypeOverride: FeishuReceiveIDType.chatID.rawValue
            )
        }
    }

    /// Feishu errors for a missing app scope (99991672, 99991679) and for an operator that is neither
    /// the group's owner nor an admin (232002, 232016, 232017).
    nonisolated static let groupRenamePermissionErrorCodes: Set<Int> = [99991672, 99991679, 232002, 232016, 232017]

    /// Missing scopes and missing group rights won't fix themselves; anything else is retried.
    nonisolated static func isPermanentGroupRenameFailure(_ error: Error) -> Bool {
        switch error as? FeishuBridgeError {
        case .apiError(let code, _):
            return groupRenamePermissionErrorCodes.contains(code)
        case .httpFailure(let status, _):
            return status == 403
        default:
            return false
        }
    }

    // MARK: - Session Layout Delivery

    /// Publishes a card into the conversation behind one of the binding's roots (the streaming root
    /// by default): a reply inside the topic thread for a `.topic` root, or a top-level message in
    /// the root's chat for a `.flat` root.
    func sendSessionCard(
        for binding: FeishuTopicBinding,
        rootMessageID: String? = nil,
        cardData: Data
    ) async throws -> String {
        let root = rootMessageID ?? binding.rootMessageID
        let prefs = env.preferences()
        guard binding.layout(forRoot: root) == .flat else {
            return try await messaging.replyCardInThread(rootMessageID: root, cardData: cardData, preferences: prefs)
        }
        var receiveID = binding.chatID(forRoot: root)
        var receiveType: String? = receiveID == nil ? nil : FeishuReceiveIDType.chatID.rawValue
        // A direct-message root posted to the owner's open_id has no chat ID. Address the owner
        // explicitly so its output never follows a later change of the default target to a group.
        if receiveID == nil, binding.chatType(forRoot: root) == "p2p", !prefs.trimmedOwnerOpenID.isEmpty {
            receiveID = prefs.trimmedOwnerOpenID
            receiveType = FeishuReceiveIDType.openID.rawValue
        }
        return try await messaging.postCard(
            cardData: cardData,
            preferences: prefs,
            receiveIDOverride: receiveID,
            receiveIDTypeOverride: receiveType
        )
    }

    /// Layout for a session root published to a chat. A topic-only group (`chat_mode == "topic"`)
    /// opens a topic for every message, so where Fugue knows the chat is one, it keeps the topic layout.
    func sessionLayout(forChatType chatType: String, chatID: String?) -> FeishuSessionLayout {
        let prefs = env.preferences()
        let layout = prefs.sessionLayout(forChatType: chatType)
        if layout == .flat,
           let chatID, !chatID.isEmpty,
           chatID == prefs.trimmedTargetID,
           env.boundChatMode() == "topic" {
            return .topic
        }
        return layout
    }

    /// With "Repost finished replies" on, sends a turn's final card again as a new message and recalls
    /// `oldCardID`, the card that showed the turn's progress: Feishu raises no unread badge or @mention
    /// alert for a card that is only updated. Returns the new card's ID, or nil when the card should be
    /// patched in place instead: the setting is off, the card is a session's root, or sending failed.
    func repostFinishedTurnCard(_ oldCardID: String, for binding: FeishuTopicBinding, cardData: Data) async -> String? {
        let prefs = env.preferences()
        guard prefs.repostFinishedTurnCards,
              !oldCardID.isEmpty,
              !binding.isKnownRootMessageID(oldCardID),
              let newCardID = await sendSessionCardWithRetry(for: binding, cardData: cardData) else {
            return nil
        }
        if !(await messaging.deleteMessage(messageID: oldCardID, preferences: prefs)) {
            FeishuBridgeLogger.sync.warning("Could not recall the card of a finished turn after sending it again")
        }
        return newCardID
    }

    func sendSessionCardWithRetry(
        for binding: FeishuTopicBinding,
        rootMessageID: String? = nil,
        cardData: Data
    ) async -> String? {
        await withSendRetries(label: "sendSessionCard") { _ in
            try await self.sendSessionCard(for: binding, rootMessageID: rootMessageID, cardData: cardData)
        }
    }

    /// Replies to `msg` where it was sent: inside its thread, or as a quoted reply in the main chat.
    @discardableResult
    func replyCardInPlace(to msg: FeishuInboundMessage, cardData: Data) async -> String? {
        guard !msg.messageID.isEmpty else { return nil }
        let inThread = !(msg.rootID ?? "").isEmpty
        return await withSendRetries(label: "replyCardInPlace") { prefs in
            try await self.messaging.replyCard(messageID: msg.messageID, cardData: cardData, inThread: inThread, preferences: prefs)
        }
    }

    /// Answers an inbound message with a notice card in the layout of the conversation it came from.
    /// In a flat conversation the card quotes the message in the main chat; otherwise it lands in
    /// the thread of the message's root, or of `fallbackRootMessageID` for a top-level message.
    @discardableResult
    func replyNoticeCard(
        to msg: FeishuInboundMessage,
        binding: FeishuTopicBinding?,
        fallbackRootMessageID: String,
        cardData: Data
    ) async -> String? {
        let messageRoot = (msg.rootID ?? "").isEmpty ? nil : msg.rootID
        let layout: FeishuSessionLayout
        if let binding {
            let knownRoot = messageRoot.flatMap { binding.isKnownRootMessageID($0) ? $0 : nil }
            layout = binding.layout(forRoot: knownRoot ?? binding.rootMessageID)
        } else {
            layout = env.preferences().sessionLayout(forChatType: msg.chatType)
        }
        if layout == .flat, !msg.messageID.isEmpty {
            return await withSendRetries(label: "replyNoticeCard") { prefs in
                try await self.messaging.replyCard(
                    messageID: msg.messageID,
                    cardData: cardData,
                    inThread: false,
                    preferences: prefs
                )
            }
        }
        let targetRoot = messageRoot ?? fallbackRootMessageID
        guard !targetRoot.isEmpty else { return nil }
        return await replyCardInThreadWithRetry(rootMessageID: targetRoot, cardData: cardData)
    }
}
