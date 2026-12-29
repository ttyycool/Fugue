import Foundation
import FugueCodingAgents

enum FeishuSessionClearOrigin: Equatable, Sendable {
    case feishuInbound
    case localTerminal
}

/// Dual-signal local CLI `/clear` / `/new` / `/reset` detection and unified Feishu clear-card pipeline.
/// Signal 1 intercepts unmodified Enter/inline submission against the rendered terminal composer snapshot
/// and confirms post-Enter; Signal 2 consumes `SessionStart` hook metadata (`source`, `session_id`)
/// forwarded via `agent_hook`. Both signals share deduplication and `completeSessionClearLocked`.
extension FeishuBridgeTopicSharing {
    private enum LocalClearConfirmationResult {
        case confirmed(newSessionID: String?)
        case rejected
        case inconclusive
    }

    func cancelPendingLocalClear(for paneID: UUID) {
        guard let removed = pendingLocalClears.removeValue(forKey: paneID) else { return }
        removed.task?.cancel()
    }

    func cancelAllPendingLocalClears() {
        let existing = pendingLocalClears
        pendingLocalClears.removeAll()
        for entry in existing.values {
            entry.task?.cancel()
        }
    }

    /// True when a clear card was just emitted for `paneID` and no genuine new activity has happened since.
    func isDuplicateClear(for paneID: UUID, now: Date) -> Bool {
        guard let state = topicStore.paneStates[paneID],
              let lastAt = state.lastSessionClearedAt else {
            return false
        }
        guard !state.hasObservedActivitySinceLastClear else {
            return false
        }
        return now.timeIntervalSince(lastAt) < localClearDedupWindow
    }

    private func sleepForLocalClear(seconds: TimeInterval) async {
        guard seconds > 0 else { return }
        if let launchSleep {
            await launchSleep(seconds)
        } else {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        }
    }

    // MARK: - Unified Clear Card & State Reset (Caller Holds Pane Lock)

    /// Emits the Feishu Session Cleared card and resets streaming/session-tracking state for `pane`.
    /// Must be invoked while holding the per-pane lock.
    func completeSessionClearLocked(
        command: String,
        origin: FeishuSessionClearOrigin,
        activeBinding: FeishuTopicBinding,
        storedPreClearBinding: FeishuTopicBinding? = nil,
        pane: TerminalPane,
        in model: WorkspaceModel,
        turnMentionID: String?,
        agentName: String,
        tabTitle: String,
        displayPath: String,
        previousSession: ClearedSessionMetadata,
        newSessionID: String?,
        baselineCleanLines: [String],
        deliverCommand: (() -> Void)? = nil
    ) async {
        let now = launchClock()
        let trimmedCommand = command.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmedCommand.split(whereSeparator: { $0.isWhitespace })
        let isBareClear = parts.count <= 1

        let baseStoredBinding = storedPreClearBinding ?? topicStore.binding(for: pane.id) ?? activeBinding
        let storedRootMessageID = baseStoredBinding.rootMessageID

        let resolvedNewSessionKey: String? = {
            guard let cleanNewID = newSessionID?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !cleanNewID.isEmpty,
                  let agent = CodingAgent.detect(programName: pane.programName) ?? CodingAgent.detect(text: agentName) else {
                return nil
            }
            return "\(agent.rawValue):\(cleanNewID)"
        }()

        let existingKey = topicStore.paneStates[pane.id]?.activeAgentSessionKey
        let preservedNewKey: String? = {
            guard resolvedNewSessionKey == nil,
                  origin == .localTerminal,
                  let existingKey,
                  !existingKey.isEmpty,
                  existingKey != activeBinding.agentSessionKey,
                  Self.extractSessionID(fromIdentityKey: existingKey) != previousSession.sessionID else {
                return nil
            }
            return existingKey
        }()
        let effectiveNewSessionKey = resolvedNewSessionKey ?? preservedNewKey

        // Snapshot pre-clear Track A turn boundary, session identity, and Track B screen BEFORE
        // delivering `/clear` or `/new <prompt>` and before awaiting confirmation card HTTP I/O
        // so fast replies or interleaved sync ticks never replay cleared history or clobber state.
        let existingSuppression = topicStore.paneStates[pane.id]?.clearedSessionSuppression
        let previousLocation = topicStore.paneStates[pane.id]?.lastSessionLocation?.location
        let previousActiveKey = topicStore.paneStates[pane.id]?.activeAgentSessionKey
        let previousBindingKey = activeBinding.agentSessionKey
        let previousCustomKey = syncEngine.sessionIdentityProvider?(pane)
        let hasObservedNewSession = previousLocation != nil
            || (previousActiveKey?.isEmpty == false)
            || (previousBindingKey?.isEmpty == false)
            || (previousCustomKey?.isEmpty == false && existingSuppression?.suppresses(sessionKey: previousCustomKey) != true)
        let resolvedClearedKey: String? = {
            if let key = previousLocation?.identityKey, !key.isEmpty, key != effectiveNewSessionKey { return key }
            if let key = previousActiveKey, !key.isEmpty, key != effectiveNewSessionKey { return key }
            if let key = previousBindingKey, !key.isEmpty, key != effectiveNewSessionKey { return key }
            if let customKey = previousCustomKey, !customKey.isEmpty, customKey != effectiveNewSessionKey { return customKey }
            if existingSuppression == nil, let rawID = previousSession.sessionID, !rawID.isEmpty {
                let paneProgram = FeishuBridgeSyncEngine.resolvedAgentProgramName(
                    for: pane,
                    existingAgentName: activeBinding.agentName
                )
                if let agent = CodingAgent.detect(programName: paneProgram) ?? CodingAgent.detect(text: agentName) {
                    let candidate = "\(agent.rawValue):\(rawID)"
                    return candidate == effectiveNewSessionKey ? nil : candidate
                }
                return rawID == effectiveNewSessionKey ? nil : rawID
            }
            return nil
        }()
        let previousPath = (previousLocation?.identityKey == effectiveNewSessionKey)
            ? nil
            : previousLocation?.url.path
        let previousFileStamp = previousPath.flatMap {
            AgentTranscriptTailReader.fileInodeAndSize(atPath: $0)
        }
        let preClearTrackALines: [String] = topicStore.paneStates[pane.id]?.lastTrackAStream?.lines
            ?? syncEngine.readTrackAStreamLinesWithCut(for: pane, applySuppressionLift: false).lines
            ?? []

        // Arm suppression and reset per-session caches synchronously BEFORE delivering command or HTTP I/O.
        var nextBuffer = topicStore.paneStates[pane.id]?.streamBuffer ?? FeishuTerminalStreamBuffer()
        nextBuffer.rebaselineToCurrentHistory(cleanLines: baselineCleanLines)
        topicStore.paneStates[pane.id, default: FeishuPaneState()].streamBuffer = nextBuffer
        topicStore.recordExitCacheText("", for: pane.id)
        topicStore.clearTrackedTranscriptLocation(for: pane.id)
        pane.markAgentSessionCleared()
        syncEngine.sessionLocationProbeCache.clear()
        syncEngine.clearTurnAcknowledgement(for: pane.id)
        syncEngine.clearStatuslineSnapshot(for: pane.id, removeDirectory: false)
        AgentRegistry.invalidateSessionLocationCaches(
            pid: pane.controlMetrics.pid,
            foregroundGroup: pane.foregroundGroup
        )

        if hasObservedNewSession || existingSuppression == nil {
            if resolvedClearedKey != nil || previousPath != nil {
                let matchesExistingWithoutPath = previousPath == nil
                    && existingSuppression?.suppresses(sessionKey: resolvedClearedKey) == true
                if !matchesExistingWithoutPath {
                    topicStore.paneStates[pane.id, default: FeishuPaneState()].clearedSessionSuppression = FeishuClearedSessionSuppression(
                        sessionKey: resolvedClearedKey,
                        transcriptPath: previousPath,
                        baselineTrackALines: preClearTrackALines,
                        baselineFileInode: previousFileStamp?.inode,
                        baselineCommittedOffset: previousFileStamp?.size,
                        clearedAt: now
                    )
                }
                if let key = resolvedClearedKey, !key.isEmpty {
                    topicStore.paneStates[pane.id, default: FeishuPaneState()].recentlyClearedSessionKeys.insert(key)
                    if let rawID = Self.extractSessionID(fromIdentityKey: key) {
                        topicStore.paneStates[pane.id, default: FeishuPaneState()].recentlyClearedSessionKeys.insert(rawID)
                    }
                }
            }
        }

        var paneState = topicStore.paneStates[pane.id] ?? FeishuPaneState()
        paneState.lastTrackAStream = nil
        paneState.latestUsage = nil
        paneState.lastCompletedTurnElapsedSeconds = nil
        paneState.hookTurnEndedAt = nil
        paneState.didSplitAfterProactiveSendInCurrentTurn = false
        paneState.lastCompletedTailCardID = nil
        paneState.pendingUnsyncedDesktopCards.removeAll()
        paneState.activeAgentSessionKey = effectiveNewSessionKey
        paneState.lastSessionKeyProbeAt = nil
        paneState.lastSessionObservedAt = nil
        paneState.lastKnownSessionTitle = nil
        paneState.lastSyncedSnapshot = nil
        paneState.isAwaitingResumeSelection = false
        paneState.revivedAt = nil
        paneState.awaitingRevivedTrackABaseline = false
        paneState.pendingRevivedTrackATransition = false
        paneState.awaitingRevivedInitialContent = false
        paneState.resumeSettleUntil = isBareClear ? now.addingTimeInterval(2.5) : nil
        paneState.lastTurnOutputAt = nil
        paneState.awaitingPostClearTurnOutput = true
        paneState.hasObservedPostClearContentOutput = false
        paneState.lastObservedTurnText = ""
        paneState.observedOSCWorking = false
        paneState.scheduledIdleSettleGeneration = (paneState.scheduledIdleSettleGeneration ?? 0) &+ 1
        paneState.scheduledPostCompletionRecheckGeneration = (paneState.scheduledPostCompletionRecheckGeneration ?? 0) &+ 1
        paneState.scheduledRateLimitRetryGeneration = (paneState.scheduledRateLimitRetryGeneration ?? 0) &+ 1
        paneState.lastSessionClearedAt = now
        paneState.hasObservedActivitySinceLastClear = false
        if origin == .feishuInbound {
            paneState.suppressLocalClearDetectionUntil = now.addingTimeInterval(localClearDedupWindow)
        }
        topicStore.paneStates[pane.id] = paneState
        syncEngine.notifyPaneStateCleared(for: pane.id)

        let detectedClearAgent = CodingAgent.detect(programName: pane.programName)
            ?? CodingAgent.detect(text: agentName)
        let appliedClearPlaceholder: String? = SessionClearTabNamingPreference.isEnabled(model.preferencesStore.defaults)
            ? model.applySessionClearTabPlaceholder(
                forPaneID: pane.id,
                detectedAgent: detectedClearAgent,
                now: now
            )
            : nil
        let effectiveTabTitle = appliedClearPlaceholder ?? tabTitle

        let preSendStreamingMessageID = baseStoredBinding.streamingMessageID
        var updated = baseStoredBinding
        updated.workspaceName = model.workspaceName
        updated.tabTitle = effectiveTabTitle
        updated.agentName = agentName
        updated.displayPath = displayPath
        updated.agentSessionKey = effectiveNewSessionKey
        updated.pendingTurnPrompt = nil
        updated.pendingTurnSentAt = nil
        updated.turnLaunchCommand = nil
        updated.notifyOpenID = turnMentionID
        updated.pendingCompletionNotifyOpenID = nil
        updated.pendingCompletionIsLocalTurn = nil
        updated.pendingTurnStartedAt = nil
        updated.hasObservedTurnWorkingOrOutput = nil
        updated.lastSegmentIndex = 1
        updated.lastPendingPrompt = nil
        updated.lastMentionOpenID = nil
        updated.activityState = .idle
        updated.lastUpdatedAt = Date()
        topicStore.setBinding(updated, for: pane.id)
        if appliedClearPlaceholder != nil {
            syncEngine.requestImmediateFlatGroupAutoRename(forPaneID: pane.id, now: now)
        }

        deliverCommand?()

        if (isBareClear && activeBinding.activityState != .idle) || activeBinding.tabTitle != effectiveTabTitle {
            var idleRootSnapshot = activeBinding
            idleRootSnapshot.workspaceName = model.workspaceName
            idleRootSnapshot.tabTitle = effectiveTabTitle
            idleRootSnapshot.agentName = agentName
            idleRootSnapshot.displayPath = displayPath
            idleRootSnapshot.activityState = isBareClear ? .idle : activeBinding.activityState
            await syncEngine.patchAllTopicRootCards(for: idleRootSnapshot, activityState: idleRootSnapshot.activityState)
        }

        var confirmReplyID: String?
        if let clearCardData = try? FeishuStreamingCardBuilder.buildSessionClearedCardData(
            agentName: agentName,
            tabTitle: effectiveTabTitle,
            displayPath: displayPath,
            command: trimmedCommand,
            previousSessionName: previousSession.sessionName,
            previousSessionID: previousSession.sessionID,
            mentionOpenID: nil,
            isLocalOrigin: origin == .localTerminal
        ) {
            confirmReplyID = await syncEngine.sendSessionCardWithRetry(
                for: activeBinding,
                cardData: clearCardData
            )
        }

        // Re-read the latest stored binding and compare against `storedRootMessageID` so an
        // unbound topic is never resurrected while shared dual-root replies (e.g. from the
        // original DM thread) still complete their clear state update cleanly.
        guard var postSendBinding = topicStore.binding(for: pane.id),
              postSendBinding.rootMessageID == storedRootMessageID else {
            return
        }
        if let confirmReplyID {
            if postSendBinding.streamingMessageID == preSendStreamingMessageID {
                postSendBinding.streamingMessageID = confirmReplyID
            }
            postSendBinding.appendHistoricalCardID(confirmReplyID)
        }
        if origin == .feishuInbound, isBareClear, topicStore.paneStates[pane.id]?.clearedSessionSuppression != nil {
            // Absorb ONLY a cleared empty screen or the bare `/clear` command echo prefix that
            // landed in the PTY during the confirmation HTTP round-trip; if legitimate desktop
            // Track B output already appeared beyond the echo prefix, clear `resumeSettleUntil`
            // so the next sync tick streams that desktop output instead of swallowing it.
            let postClearScreenLines = syncEngine.captureScreenOnlyCleanLines(from: pane)
            let echoEval = Self.bareClearEchoBaselineEvaluation(
                preClear: baselineCleanLines,
                postClear: postClearScreenLines
            )
            if let echoOnlyBaseline = echoEval.baseline {
                var settledBuffer = topicStore.paneStates[pane.id]?.streamBuffer ?? nextBuffer
                settledBuffer.rebaselineToCurrentHistory(cleanLines: echoOnlyBaseline)
                topicStore.paneStates[pane.id, default: FeishuPaneState()].streamBuffer = settledBuffer
            }
            topicStore.paneStates[pane.id]?.resumeSettleUntil = echoEval.hasNonEchoOutput
                ? nil
                : launchClock().addingTimeInterval(2.5)
        }
        postSendBinding.lastUpdatedAt = Date()
        topicStore.setBinding(postSendBinding, for: pane.id)
        topicStore.paneStates[pane.id, default: FeishuPaneState()].lastPatchTime = Date()
        topicStore.persistBindings(immediate: true)
        scheduleDelayedSync(for: pane.id)
    }

    // MARK: - Signal 1: Synchronous PTY Submission Observation & Confirmation

    /// Inspects non-Feishu PTY input right before `TerminalPane.send` enqueues it so Enter submissions
    /// on `/clear` / `/new` / `/reset` capture pre-clear state and confirm after the CLI processes it.
    func handleLocalPaneInput(pane: TerminalPane, data: Data, origin: TerminalInputOrigin) {
        guard origin != .feishuBridge else { return }
        guard data.contains(0x0d) || data.contains(0x0a) || data.contains(0x1b) else { return }

        let prefs = env.preferences()
        guard prefs.enabled, prefs.isConfigured else { return }
        guard let binding = topicStore.binding(for: pane.id) else { return }

        let now = launchClock()
        if let suppressUntil = topicStore.paneStates[pane.id]?.suppressLocalClearDetectionUntil,
           now < suppressUntil {
            return
        }

        guard let (model, livePane) = syncEngine.locatePane(pane.id),
              livePane === pane,
              !pane.isClosed,
              pane.exited == nil,
              FeishuBridgeSyncEngine.isAgentRunningInForeground(pane) else {
            return
        }

        let detectedAgent = CodingAgent.detect(programName: pane.programName)
            ?? CodingAgent.detect(text: binding.agentName)
        let snapshot = syncEngine.viewportSnapshot(for: pane)
        guard let command = FeishuTerminalOutputSegmenter.submittedSlashClearCommand(
            fromInputBytes: data,
            viewportSnapshot: snapshot,
            agent: detectedAgent
        ) else {
            return
        }

        let trimmedCommand = command.trimmingCharacters(in: .whitespacesAndNewlines)
        let isBareClear = trimmedCommand.split(whereSeparator: { $0.isWhitespace }).count <= 1
        let preScreenLines = syncEngine.captureScreenCleanLines(from: pane)
        let preSessionKey = topicStore.paneStates[pane.id]?.activeAgentSessionKey
            ?? binding.agentSessionKey
            ?? pane.restoredAgentSessionKey
        let tab = model.tabs.first { $0.paneIDs.contains(pane.id) }
        let agentName = FeishuBridgeSyncEngine.resolveAgentDisplayName(for: pane, preserving: binding.agentName)
        let tabTitle = tab?.label ?? (pane.title.isEmpty ? model.workspaceName : pane.title)
        let displayPath = pane.displayPath.isEmpty ? pane.cwd : pane.displayPath
        let tabLabel = tab?.label
        let preSubmitPaneTitle = pane.title
        let preSubmitBindingTabTitle = binding.tabTitle
        let preSubmitWorkspaceName = model.workspaceName
        let cachedPre = cachedPreviousSessionMetadata(
            for: pane,
            in: model,
            binding: binding,
            tabLabel: tabLabel,
            tabTitle: tabTitle,
            agentName: agentName,
            detectedAgent: detectedAgent
        )

        cancelPendingLocalClear(for: pane.id)
        let token = UUID()
        var candidate = PendingLocalClearCandidate(
            token: token,
            paneID: pane.id,
            command: trimmedCommand,
            isBareClear: isBareClear,
            submittedAt: now,
            preSubmitGeneration: pane.terminalGeneration,
            preSubmitScreenLines: preScreenLines,
            preSubmitSessionKey: preSessionKey,
            preSubmitTabTitle: tabTitle,
            preSubmitAgentName: agentName,
            preSubmitDisplayPath: displayPath,
            detectedAgent: detectedAgent,
            previousSession: cachedPre.metadata,
            task: nil
        )
        pendingLocalClears[pane.id] = candidate

        let confirmTask = Task { @MainActor [weak self, weak pane, weak model] in
            guard let self, let pane, let model else { return }
            if let cachedLocation = cachedPre.cachedLocation {
                let adapterTitle = await Task.detached(priority: .userInitiated) {
                    AgentRegistry.sessionTitle(for: cachedLocation)
                }.value
                if var activeCandidate = self.pendingLocalClears[pane.id],
                   activeCandidate.token == token {
                    let livePaneTitle = Self.resolveClearedSessionName(
                        adapterTitle: nil,
                        paneTitle: preSubmitPaneTitle,
                        tabLabel: nil,
                        bindingTabTitle: "",
                        workspaceName: "",
                        agentName: agentName,
                        detectedAgent: detectedAgent
                    )
                    let effectivePaneTitle = livePaneTitle
                        ?? self.topicStore.paneStates[pane.id]?.lastKnownSessionTitle
                        ?? preSubmitPaneTitle
                    let resolvedName = Self.resolveClearedSessionName(
                        adapterTitle: adapterTitle,
                        paneTitle: effectivePaneTitle,
                        tabLabel: tabLabel,
                        bindingTabTitle: preSubmitBindingTabTitle,
                        workspaceName: preSubmitWorkspaceName,
                        agentName: agentName,
                        detectedAgent: detectedAgent
                    )
                    activeCandidate.previousSession = ClearedSessionMetadata(
                        sessionName: resolvedName ?? activeCandidate.previousSession.sessionName,
                        sessionID: activeCandidate.previousSession.sessionID
                    )
                    self.pendingLocalClears[pane.id] = activeCandidate
                }
            } else {
                let capturedMetadata = await self.capturePreviousSessionMetadata(
                    for: pane,
                    in: model,
                    binding: binding,
                    tabLabel: tabLabel,
                    tabTitle: tabTitle,
                    agentName: agentName
                )
                if var activeCandidate = self.pendingLocalClears[pane.id],
                   activeCandidate.token == token {
                    let prevID = activeCandidate.previousSession.sessionID
                    let nextID = prevID ?? capturedMetadata.sessionID
                    let shouldAdoptName = prevID == nil
                        || capturedMetadata.sessionID == nil
                        || capturedMetadata.sessionID == prevID
                    let nextName = shouldAdoptName
                        ? (capturedMetadata.sessionName ?? activeCandidate.previousSession.sessionName)
                        : activeCandidate.previousSession.sessionName
                    activeCandidate.previousSession = ClearedSessionMetadata(
                        sessionName: nextName,
                        sessionID: nextID
                    )
                    self.pendingLocalClears[pane.id] = activeCandidate
                }
            }

            let delays = [self.localClearConfirmationDelay, self.localClearConfirmationRetryDelay]
            for (attempt, delay) in delays.enumerated() {
                await self.sleepForLocalClear(seconds: delay)
                guard !Task.isCancelled,
                      let liveCandidate = self.pendingLocalClears[pane.id],
                      liveCandidate.token == token,
                      !pane.isClosed,
                      pane.exited == nil,
                      self.topicStore.binding(for: pane.id) != nil,
                      FeishuBridgeSyncEngine.isAgentRunningInForeground(pane) else {
                    return
                }

                let evaluation = await self.evaluateLocalClearConfirmation(candidate: liveCandidate, pane: pane)
                guard !Task.isCancelled,
                      let currentCandidate = self.pendingLocalClears[pane.id],
                      currentCandidate.token == token else {
                    return
                }
                switch evaluation {
                case .confirmed(let newSessionID):
                    self.pendingLocalClears.removeValue(forKey: pane.id)
                    await self.finalizeLocalSessionClear(
                        paneID: pane.id,
                        command: currentCandidate.command,
                        previousSession: currentCandidate.previousSession,
                        newSessionID: newSessionID
                    )
                    return
                case .rejected:
                    self.pendingLocalClears.removeValue(forKey: pane.id)
                    return
                case .inconclusive:
                    if attempt == delays.count - 1 {
                        self.pendingLocalClears.removeValue(forKey: pane.id)
                        return
                    }
                }
            }
        }
        candidate.task = confirmTask
        if pendingLocalClears[pane.id]?.token == token {
            pendingLocalClears[pane.id] = candidate
        }
    }

    private func evaluateLocalClearConfirmation(
        candidate: PendingLocalClearCandidate,
        pane: TerminalPane
    ) async -> LocalClearConfirmationResult {
        let postSnapshot = syncEngine.viewportSnapshot(for: pane)
        let postScreenLines = syncEngine.captureScreenCleanLines(from: pane)
        let freshSessionKey = await probeFreshSessionKey(for: pane)
        let isWorkingNow = FeishuBridgeSyncEngine.resolveActivityStatus(from: pane) == .working
        switch SessionClearConfirmationEvaluator.evaluate(
            detectedAgent: candidate.detectedAgent,
            isBareClear: candidate.isBareClear,
            preSubmitSessionKey: candidate.preSubmitSessionKey,
            freshSessionKey: freshSessionKey,
            preSubmitGeneration: candidate.preSubmitGeneration,
            postGeneration: pane.terminalGeneration,
            preSubmitScreenLines: candidate.preSubmitScreenLines,
            postScreenLines: postScreenLines,
            postViewportSnapshot: postSnapshot,
            isWorkingNow: isWorkingNow
        ) {
        case .confirmed(let newSessionID):
            return .confirmed(newSessionID: newSessionID)
        case .rejected:
            return .rejected
        case .inconclusive:
            return .inconclusive
        }
    }

    private func probeFreshSessionKey(for pane: TerminalPane) async -> String? {
        if let custom = syncEngine.sessionIdentityProvider {
            return custom(pane)
        }
        let programName = pane.programName
        let pid = pane.controlMetrics.pid
        let foregroundGroup = pane.foregroundGroup
        syncEngine.sessionLocationProbeCache.clear()
        AntigravityTitleResolver.shared.invalidateProcess(pid)
        CodexTitleResolver.shared.invalidateProcess(pid, foregroundGroup: foregroundGroup)
        guard pid > 0 || foregroundGroup > 0 else { return nil }
        return await Task.detached(priority: .userInitiated) {
            AgentRegistry.locateSession(
                programName: programName,
                pid: pid,
                foregroundGroup: foregroundGroup
            )?.identityKey
        }.value
    }

    // MARK: - Signal 2: Authoritative `SessionStart` Hook Payload Handling

    /// Processes `SessionStart` metadata forwarded via `fugue block call agent_hook`
    /// (`source`, `session_id`) to emit or accelerate the Feishu Session Cleared card.
    func handleAgentSessionStartHook(
        paneID: UUID,
        agent: String,
        source: String?,
        sessionID: String?
    ) {
        let prefs = env.preferences()
        guard prefs.enabled, prefs.isConfigured else { return }
        guard let binding = topicStore.binding(for: paneID),
              let (model, pane) = syncEngine.locatePane(paneID),
              !pane.isClosed,
              pane.exited == nil else {
            return
        }

        let now = launchClock()
        let trimmedSource = source?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let normalizedSource: String? = trimmedSource.isEmpty ? nil : trimmedSource
        let trimmedSessionID = sessionID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanSessionID: String? = trimmedSessionID.isEmpty ? nil : trimmedSessionID
        let detectedAgent = CodingAgent.parse(agent)
            ?? CodingAgent.detect(programName: pane.programName)
            ?? CodingAgent.detect(text: binding.agentName)
        let newSessionKey: String? = {
            guard let cleanSessionID, let detectedAgent else { return nil }
            return "\(detectedAgent.rawValue):\(cleanSessionID)"
        }()

        if let suppressUntil = topicStore.paneStates[paneID]?.suppressLocalClearDetectionUntil,
           now < suppressUntil {
            recordObservedSessionKey(newSessionKey, paneID: paneID, binding: binding)
            return
        }

        if normalizedSource == "resume" || normalizedSource == "compact" {
            cancelPendingLocalClear(for: paneID)
            recordObservedSessionKey(newSessionKey, paneID: paneID, binding: binding)
            return
        }

        let pending = pendingLocalClears[paneID]
        if normalizedSource == "clear" {
            cancelPendingLocalClear(for: paneID)
            if topicStore.paneStates[paneID]?.localClearInFlight == true {
                if let cleanSessionID {
                    topicStore.paneStates[paneID, default: FeishuPaneState()].pendingClearHookNewSessionID = cleanSessionID
                }
                return
            }
            if let newSessionKey,
               topicStore.paneStates[paneID]?.activeAgentSessionKey == newSessionKey {
                recordObservedSessionKey(newSessionKey, paneID: paneID, binding: binding)
                return
            }
            guard !isDuplicateClear(for: paneID, now: now) else {
                recordObservedSessionKey(newSessionKey, paneID: paneID, binding: binding)
                return
            }
            let command = pending?.command ?? "/clear"
            let preCaptured = pending?.previousSession
            let targetNewID = cleanSessionID
            Task { @MainActor [weak self, weak pane, weak model] in
                guard let self, let pane, let model, !pane.isClosed else { return }
                let previousSession: ClearedSessionMetadata
                if let preCaptured {
                    previousSession = preCaptured
                } else {
                    previousSession = await self.resolveCachedPreviousSessionMetadata(
                        for: pane,
                        in: model,
                        binding: binding,
                        detectedAgent: detectedAgent
                    )
                }
                await self.finalizeLocalSessionClear(
                    paneID: paneID,
                    command: command,
                    previousSession: previousSession,
                    newSessionID: targetNewID
                )
            }
            return
        }

        guard normalizedSource == nil || normalizedSource == "startup" else {
            return
        }

        if topicStore.paneStates[paneID]?.localClearInFlight == true {
            cancelPendingLocalClear(for: paneID)
            if let cleanSessionID {
                topicStore.paneStates[paneID, default: FeishuPaneState()].pendingClearHookNewSessionID = cleanSessionID
            }
            return
        }

        if let pending {
            cancelPendingLocalClear(for: paneID)
            guard !isDuplicateClear(for: paneID, now: now) else {
                recordObservedSessionKey(newSessionKey, paneID: paneID, binding: binding)
                return
            }
            let command = pending.command
            let previousSession = pending.previousSession
            let targetNewID = cleanSessionID
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.finalizeLocalSessionClear(
                    paneID: paneID,
                    command: command,
                    previousSession: previousSession,
                    newSessionID: targetNewID
                )
            }
            return
        }

        let prevKey = topicStore.paneStates[paneID]?.activeAgentSessionKey ?? binding.agentSessionKey
        guard let prevKey, let newKey = newSessionKey, newKey != prevKey else {
            if prevKey == nil {
                pane.restoredFreshAgent = nil
                recordObservedSessionKey(newSessionKey, paneID: paneID, binding: binding)
            }
            return
        }

        // A tab restored via `freshAgent` (no persisted session ID before restart) starts a brand-new
        // conversation at boot; absorb its first `SessionStart(startup)` silently without emitting a
        // spurious `/new` card even if startup took longer than the 5s `revivedAt` window.
        if let restoredFresh = pane.restoredFreshAgent,
           let detectedAgent,
           restoredFresh.agent == detectedAgent.rawValue {
            pane.restoredFreshAgent = nil
            recordObservedSessionKey(newSessionKey, paneID: paneID, binding: binding)
            return
        }

        // Switching agent kinds (e.g. a child `agy -p` inside a `claude` pane, or launching a
        // different agent after exiting to shell) is never a `/clear` or `/new` inside `prevKey`.
        if let colon = prevKey.firstIndex(of: ":"),
           let prevAgent = CodingAgent.parse(String(prevKey[..<colon])),
           let detectedAgent,
           prevAgent != detectedAgent {
            if CodingAgent.detect(programName: pane.programName) != prevAgent
                && !FeishuBridgeSyncEngine.isAgentRunningInForeground(pane) {
                recordObservedSessionKey(newSessionKey, paneID: paneID, binding: binding)
            }
            return
        }

        let paneState = topicStore.paneStates[paneID]
        if paneState?.isAwaitingResumeSelection == true {
            return
        }
        if let settleUntil = paneState?.resumeSettleUntil, now < settleUntil {
            return
        }
        if let revivedAt = paneState?.revivedAt, now.timeIntervalSince(revivedAt) < 5.0 {
            return
        }

        let command = (detectedAgent == .claude) ? "/clear" : "/new"
        let targetNewID = cleanSessionID
        Task { @MainActor [weak self, weak pane, weak model] in
            guard let self, let pane, let model, !pane.isClosed else { return }
            let suppressAsNonClear = await self.shouldSuppressStartupSessionStartAsNonClear(
                for: pane,
                previousSessionKey: prevKey,
                expectedSessionKey: newKey
            )
            guard !suppressAsNonClear else { return }
            guard !self.isDuplicateClear(for: paneID, now: self.launchClock()) else { return }
            let previousSession = await self.resolveCachedPreviousSessionMetadata(
                for: pane,
                in: model,
                binding: binding,
                detectedAgent: detectedAgent
            )
            await self.finalizeLocalSessionClear(
                paneID: paneID,
                command: command,
                previousSession: previousSession,
                newSessionID: targetNewID
            )
        }
    }

    // MARK: - Shared Finalization & Cached Metadata Helpers

    private func recordObservedSessionKey(
        _ sessionKey: String?,
        paneID: UUID,
        binding: FeishuTopicBinding
    ) {
        guard let sessionKey, !sessionKey.isEmpty else { return }
        topicStore.paneStates[paneID, default: FeishuPaneState()].activeAgentSessionKey = sessionKey
        if binding.agentSessionKey != sessionKey {
            var updated = binding
            updated.agentSessionKey = sessionKey
            topicStore.setBinding(updated, for: paneID)
        }
    }

    private func cachedPreviousSessionMetadata(
        for pane: TerminalPane,
        in model: WorkspaceModel,
        binding: FeishuTopicBinding,
        tabLabel: String?,
        tabTitle: String,
        agentName: String,
        detectedAgent: CodingAgent?
    ) -> (metadata: ClearedSessionMetadata, cachedLocation: AgentSessionLocation?) {
        let cachedLocation = topicStore.paneStates[pane.id]?.lastSessionLocation?.location
        let cachedSessionKey = topicStore.paneStates[pane.id]?.activeAgentSessionKey
            ?? binding.agentSessionKey
            ?? pane.restoredAgentSessionKey
        let sessionID = Self.extractSessionID(fromIdentityKey: cachedSessionKey)
            ?? cachedLocation?.sessionID

        let livePaneTitle = Self.resolveClearedSessionName(
            adapterTitle: nil,
            paneTitle: pane.title,
            tabLabel: nil,
            bindingTabTitle: "",
            workspaceName: "",
            agentName: agentName,
            detectedAgent: detectedAgent
        )
        let effectivePaneTitle = livePaneTitle ?? topicStore.paneStates[pane.id]?.lastKnownSessionTitle ?? pane.title
        let sessionName = Self.resolveClearedSessionName(
            adapterTitle: nil,
            paneTitle: effectivePaneTitle,
            tabLabel: tabLabel,
            bindingTabTitle: tabTitle,
            workspaceName: model.workspaceName,
            agentName: agentName,
            detectedAgent: detectedAgent
        )
        let matchingLocation = (cachedSessionKey == nil || cachedLocation?.identityKey == cachedSessionKey)
            ? cachedLocation
            : nil
        return (ClearedSessionMetadata(sessionName: sessionName, sessionID: sessionID), matchingLocation)
    }

    private func resolveCachedPreviousSessionMetadata(
        for pane: TerminalPane,
        in model: WorkspaceModel,
        binding: FeishuTopicBinding,
        detectedAgent: CodingAgent?
    ) async -> ClearedSessionMetadata {
        let tab = model.tabs.first { $0.paneIDs.contains(pane.id) }
        let agentName = FeishuBridgeSyncEngine.resolveAgentDisplayName(for: pane, preserving: binding.agentName)
        let effectiveTabLabel = tab?.clearPlaceholder?.previousTabLabel ?? tab?.label
        let effectiveBindingTitle = binding.tabTitle.isEmpty
            ? (effectiveTabLabel ?? (pane.title.isEmpty ? model.workspaceName : pane.title))
            : binding.tabTitle
        let cached = cachedPreviousSessionMetadata(
            for: pane,
            in: model,
            binding: binding,
            tabLabel: effectiveTabLabel,
            tabTitle: effectiveBindingTitle,
            agentName: agentName,
            detectedAgent: detectedAgent
        )
        guard let location = cached.cachedLocation else {
            return cached.metadata
        }
        let adapterTitle = await Task.detached(priority: .userInitiated) {
            AgentRegistry.sessionTitle(for: location)
        }.value
        let livePaneTitle = Self.resolveClearedSessionName(
            adapterTitle: nil,
            paneTitle: pane.title,
            tabLabel: nil,
            bindingTabTitle: "",
            workspaceName: "",
            agentName: agentName,
            detectedAgent: detectedAgent
        )
        let effectivePaneTitle = livePaneTitle ?? topicStore.paneStates[pane.id]?.lastKnownSessionTitle ?? pane.title
        let resolvedName = Self.resolveClearedSessionName(
            adapterTitle: adapterTitle,
            paneTitle: effectivePaneTitle,
            tabLabel: effectiveTabLabel,
            bindingTabTitle: effectiveBindingTitle,
            workspaceName: model.workspaceName,
            agentName: agentName,
            detectedAgent: detectedAgent
        )
        return ClearedSessionMetadata(sessionName: resolvedName, sessionID: cached.metadata.sessionID)
    }

    /// Returns true when a `SessionStart(source: "startup")` with a new session ID must NOT emit a
    /// `/clear` / `/new` card: either the pane's live foreground process is still locked onto
    /// `previousSessionKey` (meaning the hook came from a detached/child sub-agent), or
    /// `expectedSessionKey` is an already-populated resumed conversation.
    private func shouldSuppressStartupSessionStartAsNonClear(
        for pane: TerminalPane,
        previousSessionKey: String,
        expectedSessionKey: String
    ) async -> Bool {
        if let custom = syncEngine.sessionIdentityProvider,
           custom(pane) == previousSessionKey {
            return true
        }
        let programName = pane.programName
        let pid = pane.controlMetrics.pid
        let foregroundGroup = pane.foregroundGroup
        guard pid > 0 || foregroundGroup > 0 else { return false }
        return await Task.detached(priority: .userInitiated) {
            guard let location = AgentRegistry.locateSession(
                programName: programName,
                pid: pid,
                foregroundGroup: foregroundGroup
            ) else {
                return false
            }
            if location.identityKey == previousSessionKey {
                return true
            }
            guard location.identityKey == expectedSessionKey,
                  let reading = AgentTranscriptTailReader.shared.read(
                      location,
                      includeSummary: false,
                      includeThinking: false
                  ) else {
                return false
            }
            return FeishuTerminalOutputSegmenter.countTopLevelUserPrompts(in: reading.lines) >= 2
        }.value
    }

    private func finalizeLocalSessionClear(
        paneID: UUID,
        command: String,
        previousSession: ClearedSessionMetadata,
        newSessionID: String?
    ) async {
        if topicStore.paneStates[paneID]?.localClearInFlight == true {
            if let cleanNew = newSessionID?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanNew.isEmpty {
                topicStore.paneStates[paneID, default: FeishuPaneState()].pendingClearHookNewSessionID = cleanNew
            }
            return
        }
        topicStore.paneStates[paneID, default: FeishuPaneState()].localClearInFlight = true
        defer {
            topicStore.paneStates[paneID]?.localClearInFlight = false
            topicStore.paneStates[paneID]?.pendingClearHookNewSessionID = nil
        }

        guard await topicStore.waitForPaneIdleAndLock(
            paneID,
            holder: "finalizeLocalSessionClear",
            timeout: topicStore.inboundPaneLockTimeout
        ) else {
            return
        }
        defer { topicStore.unlockPane(paneID) }

        let prefs = env.preferences()
        guard prefs.enabled, prefs.isConfigured,
              let activeBinding = topicStore.binding(for: paneID),
              let (model, pane) = syncEngine.locatePane(paneID),
              !pane.isClosed,
              pane.exited == nil,
              !isDuplicateClear(for: paneID, now: launchClock()) else {
            return
        }

        let effectiveNewSessionID: String? = {
            if let explicit = newSessionID?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
                return explicit
            }
            if let deferred = topicStore.paneStates[paneID]?.pendingClearHookNewSessionID?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !deferred.isEmpty {
                return deferred
            }
            return nil
        }()
        if let effectiveNewSessionID,
           let prevID = previousSession.sessionID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !prevID.isEmpty,
           effectiveNewSessionID == prevID {
            return
        }

        let agentName = FeishuBridgeSyncEngine.resolveAgentDisplayName(for: pane, preserving: activeBinding.agentName)
        let tab = model.tabs.first { $0.paneIDs.contains(pane.id) }
        let tabTitle = tab?.label ?? (pane.title.isEmpty ? model.workspaceName : pane.title)
        let displayPath = pane.displayPath.isEmpty ? pane.cwd : pane.displayPath
        let blockID = "block:" + pane.id.uuidString.lowercased()
        let allowInbound = prefs.allowInboundControl
        let preResetCleanLines = syncEngine.captureCleanedTerminalLines(from: pane)

        await sealActiveSegmentCardIfNeeded(
            pane: pane,
            activeBinding: activeBinding,
            currentCleanLines: preResetCleanLines,
            agentName: agentName,
            tabTitle: tabTitle,
            displayPath: displayPath,
            blockID: blockID,
            allowInbound: allowInbound,
            prefs: prefs
        )

        let postSealNewSessionID: String? = {
            if let effectiveNewSessionID { return effectiveNewSessionID }
            if let deferred = topicStore.paneStates[paneID]?.pendingClearHookNewSessionID?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !deferred.isEmpty {
                return deferred
            }
            return nil
        }()
        let postClearScreenLines = syncEngine.captureScreenCleanLines(from: pane)
        let turnMentionID = authPolicy.resolvedMentionOpenID(
            preferred: activeBinding.notifyOpenID,
            preferences: prefs,
            botOpenID: env.botOpenID()
        )
        await completeSessionClearLocked(
            command: command,
            origin: .localTerminal,
            activeBinding: activeBinding,
            pane: pane,
            in: model,
            turnMentionID: turnMentionID,
            agentName: agentName,
            tabTitle: tabTitle,
            displayPath: displayPath,
            previousSession: previousSession,
            newSessionID: postSealNewSessionID,
            baselineCleanLines: postClearScreenLines
        )
    }
}
