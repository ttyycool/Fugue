import AppKit
import FugueCodingAgents
import FugueConfigurationValue
import XCTest
@testable import Fugue

/// A finished turn's card.
/// - "Repost finished replies": the card goes out again as a new message, so Feishu shows it as
///   unread and the @mention alerts, and the card that showed the turn's progress is recalled.
/// - Quitting with session restore keeps a finished card's state instead of marking it exited.
extension FeishuBridgeTests {
    private struct RepostHarness {
        let messaging: MockFeishuMessaging
        let model: WorkspaceModel
        let coordinator: FeishuBridgeCoordinator
        let pane: TerminalPane
        let binding: FeishuTopicBinding
        let setScreen: (String) -> Void
    }

    @MainActor
    private func makeRepostHarness(repost: Bool, tag: String) async throws -> RepostHarness {
        let messaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let pane = try XCTUnwrap(model.newTab(
            cwd: "/tmp",
            command: .testAgent(),
            label: "Claude Code"
        ))
        pane.title = "claude"
        try await waitForProcess(in: pane)
        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: messaging, modelsProvider: { [model] })
        coordinator.idleCompletionSettleInterval = 60
        var screenText = "Claude ready\n"
        coordinator.terminalCaptureProvider = { _ in screenText }
        coordinator.transcriptExtractorProvider = { _ in
            (transcript: FeishuTrackATranscript(userPrompt: nil, assistantMarkdown: nil, thinkingPreview: nil, recentTools: [], narrationSteps: [], totalToolCount: 0, turnState: .streaming), modifiedAt: Date())
        }
        var prefs = FeishuBridgePreferences(
            enabled: true, appID: "cli_\(tag)", appSecret: "sec_\(tag)", targetID: "ou_owner_\(tag)",
            receiveIDType: .openID, allowInboundControl: true, ownerOpenID: "ou_owner_\(tag)"
        )
        prefs.repostFinishedTurnCards = repost
        coordinator.setPreferences(prefs)
        let rawBinding = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        let binding = try XCTUnwrap(rawBinding)
        return RepostHarness(
            messaging: messaging, model: model, coordinator: coordinator, pane: pane, binding: binding,
            setScreen: { screenText = $0 }
        )
    }

    @MainActor
    private func sendPrompt(_ h: RepostHarness, tag: String) async {
        _ = await h.coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_\(tag)", messageID: "om_prompt_\(tag)", rootID: h.binding.rootMessageID, parentID: h.binding.rootMessageID,
            chatID: "p2p_\(tag)", chatType: "p2p", senderOpenID: "ou_owner_\(tag)", text: "fix the bug"
        )))
    }

    @MainActor
    func testFinishedTurnCardIsSentAgainAndTheProgressCardRecalled() async throws {
        let h = try await makeRepostHarness(repost: true, tag: "repost")
        defer { h.coordinator.stop(); h.model.closeAll() }
        await sendPrompt(h, tag: "repost")
        h.setScreen("Claude ready\n⏺ Fixed the bug and ran the tests.\n")
        let rawWorking = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)
        let progressCardID = try XCTUnwrap(rawWorking?.streamingMessageID)
        XCTAssertEqual(rawWorking?.activityState, .working)
        XCTAssertTrue(h.messaging.deletedMessageIDs.isEmpty, "Nothing is recalled while the turn runs")

        XCTAssertTrue(h.coordinator.handleAgentHook(paneID: h.pane.id, agent: "claude", event: "Stop"))
        let rawDone = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)
        let done = try XCTUnwrap(rawDone)

        XCTAssertEqual(done.activityState, .idle)
        XCTAssertNil(done.pendingCompletionNotifyOpenID, "The completion mention was delivered")
        XCTAssertEqual(h.messaging.deletedMessageIDs, [progressCardID])
        let finalCard = try XCTUnwrap(h.messaging.repliedCards.last)
        XCTAssertNotEqual(finalCard.id, progressCardID)
        XCTAssertEqual(finalCard.rootID, h.binding.rootMessageID, "The new card stays in the session's thread")
        let finalText = String(decoding: finalCard.data, as: UTF8.self)
        XCTAssertTrue(finalText.contains("<at id=ou_owner_repost></at>"))
        XCTAssertTrue(finalText.contains("Fixed the bug and ran the tests."))
        XCTAssertFalse(h.messaging.patchedCards.contains { $0.messageID == progressCardID && String(decoding: $0.data, as: UTF8.self).contains("<at id=") },
                       "The mention goes out in the new card, not as an edit")
        XCTAssertEqual(done.streamingMessageID, finalCard.id)
        XCTAssertTrue(done.matchesMessageID(finalCard.id), "Replies to the new card still reach the session")

        // A later tick changes nothing: the turn is reposted once.
        let rawAgain = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)
        XCTAssertEqual(rawAgain?.streamingMessageID, finalCard.id)
        XCTAssertEqual(h.messaging.deletedMessageIDs, [progressCardID])
    }

    @MainActor
    func testFinishedTurnWithoutOutputIsSentAgainToo() async throws {
        let h = try await makeRepostHarness(repost: true, tag: "repost_empty")
        defer { h.coordinator.stop(); h.model.closeAll() }
        await sendPrompt(h, tag: "repost_empty")
        let progressCardID = try XCTUnwrap(h.coordinator.boundTopics[h.pane.id]?.streamingMessageID)

        XCTAssertTrue(h.coordinator.handleAgentHook(paneID: h.pane.id, agent: "claude", event: "Stop"))
        let rawDone = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)
        let done = try XCTUnwrap(rawDone)

        XCTAssertNil(done.pendingCompletionNotifyOpenID)
        XCTAssertEqual(h.messaging.deletedMessageIDs, [progressCardID])
        let finalCard = try XCTUnwrap(h.messaging.repliedCards.last)
        XCTAssertTrue(String(decoding: finalCard.data, as: UTF8.self).contains("<at id=ou_owner_repost_empty></at>"))
        XCTAssertEqual(done.streamingMessageID, finalCard.id)
    }

    @MainActor
    func testFinishedTurnCardIsPatchedInPlaceByDefault() async throws {
        XCTAssertFalse(FeishuBridgePreferences().repostFinishedTurnCards)
        let h = try await makeRepostHarness(repost: false, tag: "patch")
        defer { h.coordinator.stop(); h.model.closeAll() }
        await sendPrompt(h, tag: "patch")
        h.setScreen("Claude ready\n⏺ Done.\n")
        let rawWorking = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)
        let progressCardID = try XCTUnwrap(rawWorking?.streamingMessageID)

        XCTAssertTrue(h.coordinator.handleAgentHook(paneID: h.pane.id, agent: "claude", event: "Stop"))
        let rawDone = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)

        XCTAssertTrue(h.messaging.deletedMessageIDs.isEmpty)
        XCTAssertEqual(rawDone?.streamingMessageID, progressCardID)
        let lastPatch = try XCTUnwrap(h.messaging.patchedCards.last)
        XCTAssertEqual(lastPatch.messageID, progressCardID)
        XCTAssertTrue(String(decoding: lastPatch.data, as: UTF8.self).contains("<at id=ou_owner_patch></at>"))
    }

    @MainActor
    func testRepostSettingSurvivesEncodingAndOldSettings() throws {
        var prefs = FeishuBridgePreferences()
        prefs.repostFinishedTurnCards = true
        let decoded = try JSONDecoder().decode(FeishuBridgePreferences.self, from: JSONEncoder().encode(prefs))
        XCTAssertTrue(decoded.repostFinishedTurnCards)
        let old = try JSONDecoder().decode(FeishuBridgePreferences.self, from: Data(#"{"format":"fugue-feishu-bridge-v1"}"#.utf8))
        XCTAssertFalse(old.repostFinishedTurnCards)
    }

    @MainActor
    private func finishTurn(_ h: RepostHarness, tag: String) async throws {
        await sendPrompt(h, tag: tag)
        h.setScreen("Claude ready\n⏺ Done.\n")
        _ = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)
        XCTAssertTrue(h.coordinator.handleAgentHook(paneID: h.pane.id, agent: "claude", event: "Stop"))
        let rawDone = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)
        XCTAssertEqual(rawDone?.activityState, .idle)
    }

    @MainActor
    func testQuitKeepsAFinishedCardWhenTheSessionIsResumed() async throws {
        let h = try await makeRepostHarness(repost: false, tag: "quit_resume")
        defer { h.coordinator.stop(); h.model.closeAll() }
        try await finishTurn(h, tag: "quit_resume")
        let patchesBefore = h.messaging.patchedCards.count

        await h.coordinator.finalizeAllBoundTopicsForShutdown(resumedPaneIDs: [h.pane.id])

        XCTAssertEqual(h.messaging.patchedCards.count, patchesBefore, "The finished card keeps its state")
        XCTAssertNil(h.coordinator.boundTopics[h.pane.id], "The binding still ends; the restored tab picks it up")
    }

    @MainActor
    func testQuitMarksAFinishedCardExitedWhenTheSessionIsNotResumed() async throws {
        let h = try await makeRepostHarness(repost: false, tag: "quit_end")
        defer { h.coordinator.stop(); h.model.closeAll() }
        try await finishTurn(h, tag: "quit_end")

        await h.coordinator.finalizeAllBoundTopicsForShutdown(resumedPaneIDs: [])

        let last = String(decoding: try XCTUnwrap(h.messaging.patchedCards.last?.data), as: UTF8.self)
        XCTAssertTrue(last.contains("Exited"))
    }

    @MainActor
    func testQuitMarksARunningTurnExitedEvenWhenTheSessionIsResumed() async throws {
        let h = try await makeRepostHarness(repost: false, tag: "quit_running")
        defer { h.coordinator.stop(); h.model.closeAll() }
        await sendPrompt(h, tag: "quit_running")
        h.setScreen("Claude ready\n⏺ Still working on it.\n")
        let rawWorking = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)
        XCTAssertEqual(rawWorking?.activityState, .working)

        await h.coordinator.finalizeAllBoundTopicsForShutdown(resumedPaneIDs: [h.pane.id])

        let last = String(decoding: try XCTUnwrap(h.messaging.patchedCards.last?.data), as: UTF8.self)
        XCTAssertTrue(last.contains("Exited"), "The quit cut the turn off")
    }

    /// Something else holds the pane as Fugue quits. The quit must not wait it out, and a session
    /// the next launch resumes must not stay an active binding: the next launch would find it
    /// without its tab and mark its cards exited although the conversation continues.
    @MainActor
    func testQuitDoesNotWaitForABusyPaneAndLeavesItsTopicForTheResume() async throws {
        let h = try await makeRepostHarness(repost: false, tag: "quit_busy")
        defer { h.coordinator.stop(); h.model.closeAll() }
        try await finishTurn(h, tag: "quit_busy")
        let patchesBefore = h.messaging.patchedCards.count
        h.coordinator.topicStore.lockPane(h.pane.id, holder: "a stuck sync")
        defer { h.coordinator.topicStore.unlockPane(h.pane.id) }

        let started = Date()
        h.coordinator.archiveActiveBindingsForShutdown()
        await h.coordinator.finalizeAllBoundTopicsForShutdown(resumedPaneIDs: [h.pane.id])

        XCTAssertLessThan(Date().timeIntervalSince(started), 1.4, "Under the quit's 1.5 s deadline")
        XCTAssertNil(h.coordinator.boundTopics[h.pane.id])
        XCTAssertEqual(h.messaging.patchedCards.count, patchesBefore, "Its cards are left as they are")
        XCTAssertNotNil(
            h.coordinator.topicStore.archivedBindingsByPaneID[h.pane.id],
            "Archived for the restored tab to take back"
        )
    }

    /// A busy pane whose session ends with the quit keeps its binding, so the next launch still
    /// finds it without its tab and marks its cards exited.
    @MainActor
    func testQuitLeavesABusyPaneThatIsNotResumedForTheNextLaunchToEnd() async throws {
        let h = try await makeRepostHarness(repost: false, tag: "quit_busy_end")
        defer { h.coordinator.stop(); h.model.closeAll() }
        try await finishTurn(h, tag: "quit_busy_end")
        h.coordinator.topicStore.lockPane(h.pane.id, holder: "a stuck sync")
        defer { h.coordinator.topicStore.unlockPane(h.pane.id) }

        h.coordinator.archiveActiveBindingsForShutdown()
        await h.coordinator.finalizeAllBoundTopicsForShutdown(resumedPaneIDs: [])

        XCTAssertNotNil(h.coordinator.boundTopics[h.pane.id])
    }

    /// The quit's deadline came before the finalizer reached a pane.
    @MainActor
    func testTopicsLeftAtTheQuitDeadlineAreLeftForTheResumeOnly() async throws {
        let h = try await makeRepostHarness(repost: false, tag: "quit_deadline")
        defer { h.coordinator.stop(); h.model.closeAll() }
        try await finishTurn(h, tag: "quit_deadline")

        h.coordinator.dropBindingsLeftForResume([UUID()])
        XCTAssertNotNil(h.coordinator.boundTopics[h.pane.id], "A pane that is not resumed keeps its binding")
        h.coordinator.dropBindingsLeftForResume([h.pane.id])
        XCTAssertNil(h.coordinator.boundTopics[h.pane.id])
    }

    func testSnapshotListsThePanesWhoseAgentIsResumed() {
        typealias S = SessionRestoreSnapshot
        let claude = UUID(), shell = UUID(), floatingCodex = UUID()
        let agent = S.Agent(agent: "claude", sessionID: "s1")
        let tiled = S.Layout.split(
            axis: .columns, ratio: 0.5,
            first: .pane(S.Pane(cwd: "/tmp", label: nil, agent: agent, previousPaneID: claude)),
            second: .pane(S.Pane(cwd: "/tmp", label: nil, agent: nil, previousPaneID: shell))
        )
        let floating = S.Floating(
            layout: .pane(S.Pane(cwd: "/tmp", label: nil, agent: S.Agent(agent: "codex", sessionID: "s2"), previousPaneID: floatingCodex)),
            frame: S.Frame(NSRect(x: 0, y: 0, width: 0.5, height: 0.5)), minimized: false
        )
        let snapshot = S(windows: [S.Window(frame: nil, sessions: [S.Session(
            name: "work", cwd: "/tmp", tabs: [S.Tab(label: nil, layout: tiled, floating: [floating], focusedPane: 0)], selectedTab: 0
        )], activeSession: 0)])
        XCTAssertEqual(snapshot.resumedAgentPaneIDs, [claude, floatingCodex])
    }

    /// Reproduces the live production stall where a long turn spans 3 cards (seg1 & seg2 sealed,
    /// seg3 active) and subsequent transcript trimming / collapsing contracts the classified slice
    /// count below the sealed prefix. Without retiring stale sealed prefix cards, every update and
    /// the final turn completion / repost were silently skipped into `sealedCardIDs`, leaving
    /// seg3 stuck in Working and `pendingCompletionNotifyOpenID` permanently armed.
    @MainActor
    func testFinishedTurnStillDeliversAndRepostsWhenSegmentsShrinkIntoSealedPrefix() async throws {
        let h = try await makeRepostHarness(repost: true, tag: "shrink_sealed")
        defer { h.coordinator.stop(); h.model.closeAll() }
        await sendPrompt(h, tag: "shrink_sealed")

        // Build a 3-segment turn (> 2 card budgets, 8,000 chars each) so seg1 and seg2 become sealed and seg3 is active.
        let chunkA = (0..<46).map { i in "  Segment-A line \(i): " + String(repeating: "a", count: 180) }.joined(separator: "\n")
        let chunkB = (0..<46).map { i in "  Segment-B line \(i): " + String(repeating: "b", count: 180) }.joined(separator: "\n")
        let chunkC = "  Segment-C progress while building MR 3."
        let threeSegScreen = "Claude ready\n> Implement four features\n\n\(chunkA)\n\n\(chunkB)\n\n\(chunkC)\n"
        h.setScreen(threeSegScreen)

        // First sync creates seg1 (sealed) + seg2 (maxNewRepliesPerTick = 2); second sync creates seg3.
        _ = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)
        let rawWorking3 = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)
        let working3 = try XCTUnwrap(rawWorking3)
        XCTAssertEqual(working3.activityState, .working)
        XCTAssertGreaterThanOrEqual(working3.lastSegmentIndex ?? 0, 3, "Expected at least 3 segments before contraction")
        let seg3CardID = working3.streamingMessageID

        // Simulate Track A trimTurns / scrollback contraction: earlier lines from Segment-A vanish so the
        // remaining text shrinks from 3 segments down to 2 segments, with the final deliverable at the tail.
        let finalReply = "All four MRs have been submitted and verified."
        let shrunkTwoSegScreen = "Claude ready\n> Implement four features\n\n\(chunkB)\n\n  \(finalReply)\n"
        h.setScreen(shrunkTwoSegScreen)

        // Mid-turn update after contraction must still reach an unsealed card (not be swallowed by sealed seg1/seg2).
        _ = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)

        // Now finish the turn via Stop hook.
        XCTAssertTrue(h.coordinator.handleAgentHook(paneID: h.pane.id, agent: "claude", event: "Stop"))
        let rawDone = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)
        let done = try XCTUnwrap(rawDone)

        XCTAssertEqual(done.activityState, .idle)
        XCTAssertNil(done.pendingCompletionNotifyOpenID, "Turn completion must clear pendingCompletionNotifyOpenID even after contraction")
        XCTAssertNil(done.pendingTurnStartedAt, "Turn completion must clear pendingTurnStartedAt")
        let finalCard = try XCTUnwrap(h.messaging.repliedCards.last)
        let finalText = String(decoding: finalCard.data, as: UTF8.self)
        XCTAssertTrue(finalText.contains(finalReply), "Final deliverable must reach the Feishu card")
        XCTAssertTrue(finalText.contains("<at id=ou_owner_shrink_sealed></at>"), "Completion mention must be delivered on the reposted final card")
        XCTAssertTrue(h.messaging.deletedMessageIDs.contains(seg3CardID), "Active progress card seg3 must be recalled when reposting the finished turn")
        XCTAssertEqual(done.streamingMessageID, finalCard.id)

        // A subsequent local turn must create a brand-new card instead of overwriting the finished turn's card.
        let cardsBeforeFollowUp = h.messaging.repliedCards.count
        h.setScreen(shrunkTwoSegScreen + "\n> Follow-up investigation prompt\n\n  Investigating now.\n")
        let rawFollowUp = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)
        let followUp = try XCTUnwrap(rawFollowUp)
        XCTAssertGreaterThan(h.messaging.repliedCards.count, cardsBeforeFollowUp, "Follow-up turn must open a new card instead of overwriting the previous turn's finished card")
        XCTAssertNotEqual(followUp.streamingMessageID, finalCard.id)
    }

    /// Defense-in-depth: even when every card currently tracked in `streamBuffer.segmentCardIDs` is
    /// sealed (for instance after a display-option toggle or an uncompacted intra-line split) and
    /// `classifiedSegments` contracts inside that sealed prefix, sync must still deliver the tail
    /// and turn completion on a fresh card instead of silently skipping all segments.
    @MainActor
    func testFinishedTurnRecoversWhenEveryTrackedSegmentCardIsAlreadySealed() async throws {
        let h = try await makeRepostHarness(repost: false, tag: "all_sealed_shrink")
        defer { h.coordinator.stop(); h.model.closeAll() }
        await sendPrompt(h, tag: "all_sealed_shrink")

        // Force a tracked buffer with 2 already-sealed cards and no unsealed tail card.
        let chunkA = (0..<46).map { i in "  Old-A \(i): " + String(repeating: "x", count: 180) }.joined(separator: "\n")
        let chunkB = "  Mid progress."
        h.setScreen("Claude ready\n> Big prompt\n\n\(chunkA)\n\n\(chunkB)\n")
        _ = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)
        var forcedBuffer = try XCTUnwrap(h.coordinator.topicStore.paneStates[h.pane.id]?.streamBuffer)
        let existingIDs = forcedBuffer.segmentCardIDs
        XCTAssertFalse(existingIDs.isEmpty)
        for cid in existingIDs {
            forcedBuffer.sealCard(cid)
        }
        h.coordinator.topicStore.paneStates[h.pane.id]?.streamBuffer = forcedBuffer

        // Now contract the visible stream to a single segment carrying the final reply and stop the turn.
        let finalReply = "Recovered final answer after all prior cards were sealed."
        h.setScreen("Claude ready\n> Big prompt\n\n  \(finalReply)\n")
        XCTAssertTrue(h.coordinator.handleAgentHook(paneID: h.pane.id, agent: "claude", event: "Stop"))

        let rawDone = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)
        let done = try XCTUnwrap(rawDone)
        XCTAssertEqual(done.activityState, .idle)
        XCTAssertNil(done.pendingCompletionNotifyOpenID)
        let posted = try XCTUnwrap(h.messaging.repliedCards.last)
        let postedText = String(decoding: posted.data, as: UTF8.self)
        XCTAssertTrue(postedText.contains(finalReply))
        XCTAssertTrue(postedText.contains("<at id=ou_owner_all_sealed_shrink></at>"))
        XCTAssertEqual(done.streamingMessageID, posted.id)
    }

    /// Directly exercises `retireLeadingSealedCards` when `seg1` and `seg2` remain uncompacted in
    /// `streamBuffer.segmentCardIDs` (for example across a mid-code-fence split) with `seg3` unsealed,
    /// and the classified output then shrinks to 2 segments: `seg3` must receive the live tail and
    /// repost cleanly on turn completion without overwriting or leaking `pendingCompletionNotifyOpenID`.
    @MainActor
    func testUncompactedSealedPrefixWithUnsealedTailRecoversAndRepostsOnContraction() async throws {
        let h = try await makeRepostHarness(repost: true, tag: "uncompacted_tail_shrink")
        defer { h.coordinator.stop(); h.model.closeAll() }
        await sendPrompt(h, tag: "uncompacted_tail_shrink")

        // Build a 3-segment turn with an unclosed code fence spanning seg1 -> seg2 -> seg3 so
        // post-loop compaction intentionally defers while inside the fence, leaving [seg1(sealed), seg2(sealed), seg3(unsealed)].
        let codeA = (0..<46).map { i in "  let a\(i) = \"" + String(repeating: "a", count: 170) + "\"" }.joined(separator: "\n")
        let codeB = (0..<46).map { i in "  let b\(i) = \"" + String(repeating: "b", count: 170) + "\"" }.joined(separator: "\n")
        let fencedThreeSeg = "Claude ready\n> Write huge snippet\n\n```swift\n\(codeA)\n\(codeB)\n  let tail = 1\n```\n"
        h.setScreen(fencedThreeSeg)

        _ = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)
        let rawWorking = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)
        let working = try XCTUnwrap(rawWorking)
        let bufferBeforeShrink = try XCTUnwrap(h.coordinator.topicStore.paneStates[h.pane.id]?.streamBuffer)
        XCTAssertGreaterThanOrEqual(bufferBeforeShrink.segmentCardIDs.count, 3, "Code fence across segments should keep sealed prefix uncompacted to exercise contraction recovery directly")
        let seg3ID = working.streamingMessageID
        XCTAssertFalse(bufferBeforeShrink.sealedCardIDs.contains(seg3ID))

        // Contract to 2 segments with a closing final answer and finish the turn.
        let finalReply = "Snippet complete and verified."
        h.setScreen("Claude ready\n> Write huge snippet\n\n\(codeB)\n\n  \(finalReply)\n")
        XCTAssertTrue(h.coordinator.handleAgentHook(paneID: h.pane.id, agent: "claude", event: "Stop"))

        let rawDone = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)
        let done = try XCTUnwrap(rawDone)
        XCTAssertEqual(done.activityState, .idle)
        XCTAssertNil(done.pendingCompletionNotifyOpenID)
        XCTAssertTrue(h.messaging.deletedMessageIDs.contains(seg3ID), "Unsealed seg3 must be recalled when reposting")
        let finalCard = try XCTUnwrap(h.messaging.repliedCards.last)
        let finalText = String(decoding: finalCard.data, as: UTF8.self)
        XCTAssertTrue(finalText.contains(finalReply))
        XCTAssertTrue(finalText.contains("<at id=ou_owner_uncompacted_tail_shrink></at>"))
        XCTAssertEqual(done.streamingMessageID, finalCard.id)
    }

    // MARK: - Background Tab Track A Late-Flush, In-Flight Dirty Queue & Blocked Re-Arming

    private static func claudeJSONLUserLine(_ text: String, timestamp: String = "2026-12-09T04:46:40.000Z") -> String {
        #"{"type":"user","timestamp":""# + timestamp + #"","message":{"role":"user","content":[{"type":"text","text":""# + text + #""}]}}"# + "\n"
    }

    private static func claudeJSONLAssistantToolLine(toolName: String, timestamp: String = "2026-12-09T04:46:42.000Z") -> String {
        #"{"type":"assistant","timestamp":""# + timestamp + #"","message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","id":"toolu_1","name":""# + toolName + #"","input":{"command":"echo hi"}}]}}"# + "\n"
    }

    private static func claudeJSONLAssistantReplyLine(_ text: String, timestamp: String = "2026-12-09T04:46:45.213Z") -> String {
        #"{"type":"assistant","timestamp":""# + timestamp + #"","message":{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":""# + text + #""}]}}"# + "\n"
    }

    @MainActor
    private func makeRealTrackAHarness(
        repost: Bool,
        tag: String,
        initialJSONL: String
    ) async throws -> (
        messaging: MockFeishuMessaging,
        model: WorkspaceModel,
        coordinator: FeishuBridgeCoordinator,
        pane: TerminalPane,
        jsonlURL: URL,
        cleanup: () -> Void
    ) {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-tracka-\(tag)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        let jsonlURL = tmpDir.appendingPathComponent("session-\(tag).jsonl")
        try Data(initialJSONL.utf8).write(to: jsonlURL)

        let messaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let pane = try XCTUnwrap(model.newTab(cwd: "/tmp", command: .testAgent("claude"), label: "bg-\(tag)"))
        pane.title = "claude"
        try await waitForProcess(in: pane)

        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: messaging, modelsProvider: { [model] })
        coordinator.idleCompletionSettleInterval = 60
        coordinator.syncEngine.minPatchInterval = 0.05
        coordinator.syncEngine.postCompletionRecheckDelay = 0.08
        let location = AgentSessionLocation(agent: .claude, sessionID: "sess-\(tag)", url: jsonlURL)
        // Use the real production `offMainResult` + `AgentTranscriptTailReader` path (no test capture providers).
        coordinator.syncEngine.sessionLocationProbeCache = FeishuSessionLocationProbeCache(
            ttl: 60,
            locator: { _, _, _ in location }
        )

        var prefs = FeishuBridgePreferences(
            enabled: true, appID: "cli_\(tag)", appSecret: "sec_\(tag)", targetID: "ou_owner_\(tag)",
            receiveIDType: .openID, allowInboundControl: true, ownerOpenID: "ou_owner_\(tag)"
        )
        prefs.repostFinishedTurnCards = repost
        coordinator.setPreferences(prefs)

        let cleanup = {
            coordinator.stop()
            model.closeAll()
            AgentTranscriptTailReader.shared.evict(path: jsonlURL.path)
            try? FileManager.default.removeItem(at: tmpDir)
        }
        return (messaging, model, coordinator, pane, jsonlURL, cleanup)
    }

    private func appendJSONL(_ line: String, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(line.utf8))
    }

    @MainActor
    private func waitUntilCondition(timeoutSeconds: TimeInterval = 2.5, _ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !predicate() {
            if Date() >= deadline {
                XCTFail("Timed out waiting for async sync condition")
                return
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    /// T1 + T12: On a quiet unselected tab whose PTY `terminalGeneration` never changes, `tickStreamingLoop`
    /// must skip when the Track A JSONL file is unchanged (T12) and immediately pick up a late JSONL
    /// write as soon as the file's stat stamp changes (T1).
    @MainActor
    func testQuietBackgroundTabSkipsUnchangedTrackAFileAndSyncsLateJSONLFlushWithoutPTYChange() async throws {
        let initial = Self.claudeJSONLUserLine("Check palace status")
            + Self.claudeJSONLAssistantToolLine(toolName: "Bash")
        let h = try await makeRealTrackAHarness(repost: false, tag: "bg_tick", initialJSONL: initial)
        defer { h.cleanup() }

        let rawBound = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: true)
        let bound = try XCTUnwrap(rawBound)
        XCTAssertEqual(bound.activityState, .idle)
        let savedSnap = try XCTUnwrap(h.coordinator.topicStore.paneStates[h.pane.id]?.lastSyncedSnapshot)
        XCTAssertEqual(savedSnap.trackAFilePath, h.jsonlURL.path)
        XCTAssertNotNil(savedSnap.trackAFileStamp)

        // T12 control: unchanged PTY generation and unchanged JSONL -> tick skips cleanly with 0 network calls.
        let repliesBeforeIdle = h.messaging.repliedCards.count
        let patchesBeforeIdle = h.messaging.patchedCards.count
        await h.coordinator.syncEngine.tickStreamingLoop()
        XCTAssertEqual(h.messaging.repliedCards.count, repliesBeforeIdle)
        XCTAssertEqual(h.messaging.patchedCards.count, patchesBeforeIdle)

        // T1 target: append final assistant reply to JSONL WITHOUT changing pane.terminalGeneration.
        let genBefore = h.pane.terminalGeneration
        let finalReply = "Late final reply flushed after PTY went completely quiet."
        try appendJSONL(Self.claudeJSONLAssistantReplyLine(finalReply), to: h.jsonlURL)
        XCTAssertEqual(h.pane.terminalGeneration, genBefore)

        // Wait past short minPatchInterval so the tick patches immediately.
        try await Task.sleep(nanoseconds: 70_000_000)
        await h.coordinator.syncEngine.tickStreamingLoop()

        let delivered = h.messaging.patchedCards.contains {
            String(decoding: $0.data, as: UTF8.self).contains(finalReply)
        } || h.messaging.repliedCards.contains {
            String(decoding: $0.data, as: UTF8.self).contains(finalReply)
        }
        XCTAssertTrue(delivered, "Background tab must sync late Track A JSONL flush without needing a tab switch or PTY output")
        let updatedSnap = try XCTUnwrap(h.coordinator.topicStore.paneStates[h.pane.id]?.lastSyncedSnapshot)
        XCTAssertNotEqual(updatedSnap.trackAFileStamp, savedSnap.trackAFileStamp)
    }

    /// T2: Reproduces `notebook-briefing-palace` at 12:46:45 — `Stop` hook triggers completion and repost
    /// ~100ms BEFORE Claude flushes the final assistant message to `.jsonl`, even when the catch-up hits
    /// `minPatchInterval`. Post-completion recheck + rate-limit retry must automatically patch the final
    /// reply onto the reposted card while preserving `@mention` and without posting duplicate cards.
    @MainActor
    func testStopHookRacingAheadOfJSONLFlushAutomaticallyPatchesRepostedCard() async throws {
        let initial = Self.claudeJSONLUserLine("Summarize weekly status")
            + Self.claudeJSONLAssistantToolLine(toolName: "Read")
        let h = try await makeRealTrackAHarness(repost: true, tag: "stop_race", initialJSONL: initial)
        defer { h.cleanup() }
        // Keep minPatchInterval slightly longer than postCompletionRecheckDelay so rate-limit retry is also exercised.
        h.coordinator.syncEngine.minPatchInterval = 0.20
        h.coordinator.syncEngine.postCompletionRecheckDelay = 0.06

        let rawStopBinding = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: true)
        let binding = try XCTUnwrap(rawStopBinding)
        _ = await h.coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt-stop-race",
            messageID: "om_stop_race",
            rootID: binding.rootMessageID,
            parentID: binding.rootMessageID,
            chatID: "p2p_stop_race",
            chatType: "p2p",
            senderOpenID: "ou_owner_stop_race",
            text: "Summarize weekly status"
        )))

        // Working sync while only tool_use is in JSONL.
        _ = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)

        // Stop hook fires BEFORE final assistant message lands on disk.
        XCTAssertTrue(h.coordinator.handleAgentHook(paneID: h.pane.id, agent: "claude", event: "Stop"))
        try await waitUntilCondition {
            h.coordinator.topicStore.binding(for: h.pane.id)?.pendingCompletionNotifyOpenID == nil
                && !h.messaging.deletedMessageIDs.isEmpty
        }
        let repostedCardID = try XCTUnwrap(h.coordinator.topicStore.binding(for: h.pane.id)?.streamingMessageID)
        let replyCountAfterStop = h.messaging.repliedCards.count

        // Simulate Claude flushing final reply to JSONL 30ms later (zero PTY change).
        let finalReply = "All 4 sections compiled and verified with zero regressions."
        try appendJSONL(Self.claudeJSONLAssistantReplyLine(finalReply), to: h.jsonlURL)

        // Post-completion recheck + rate-limit deferred retry must patch `repostedCardID` automatically.
        try await waitUntilCondition(timeoutSeconds: 2.5) {
            h.messaging.patchedCards.contains {
                $0.messageID == repostedCardID && String(decoding: $0.data, as: UTF8.self).contains(finalReply)
            }
        }
        let latestPatch = try XCTUnwrap(h.messaging.patchedCards.last { $0.messageID == repostedCardID })
        let patchText = String(decoding: latestPatch.data, as: UTF8.self)
        XCTAssertTrue(patchText.contains(finalReply))
        XCTAssertTrue(patchText.contains("<at id=ou_owner_stop_race></at>"), "Late catch-up patch must preserve the completion @mention")
        XCTAssertEqual(h.messaging.repliedCards.count, replyCountAfterStop, "Catch-up must patch in place without sending duplicate cards")
    }

    /// T3: If the agent flushes the final assistant message to JSONL WHILE the Stop-hook HTTP request is
    /// still in flight, `syncPaneInternal` must record the pre-read file stamp, detect the on-disk change
    /// immediately on exit, and queue a follow-up drain without waiting for the next tick.
    @MainActor
    func testJSONLFlushDuringInFlightSyncQueuesImmediateCatchUpDrain() async throws {
        let initial = Self.claudeJSONLUserLine("Audit release notes")
            + Self.claudeJSONLAssistantToolLine(toolName: "Bash")
        let h = try await makeRealTrackAHarness(repost: true, tag: "inflight_flush", initialJSONL: initial)
        defer { h.cleanup() }
        h.coordinator.syncEngine.minPatchInterval = 0.02
        // Disable post-completion recheck to prove the immediate in-flight stat check alone triggers the drain.
        h.coordinator.syncEngine.postCompletionRecheckDelay = 0

        let rawStopBinding = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: true)
        let binding = try XCTUnwrap(rawStopBinding)
        _ = await h.coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt-inflight",
            messageID: "om_inflight",
            rootID: binding.rootMessageID,
            parentID: binding.rootMessageID,
            chatID: "p2p_inflight",
            chatType: "p2p",
            senderOpenID: "ou_owner_inflight_flush",
            text: "Audit release notes"
        )))
        _ = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)

        let lateReply = "Written mid-HTTP while repostFinishedTurnCard was in flight."
        var didAppendMidHTTP = false
        h.messaging.onReplyCardInThread = { [jsonlURL = h.jsonlURL] _ in
            guard !didAppendMidHTTP else { return }
            didAppendMidHTTP = true
            try? self.appendJSONL(Self.claudeJSONLAssistantReplyLine(lateReply), to: jsonlURL)
        }

        XCTAssertTrue(h.coordinator.handleAgentHook(paneID: h.pane.id, agent: "claude", event: "Stop"))
        try await waitUntilCondition(timeoutSeconds: 2.5) {
            h.messaging.patchedCards.contains {
                String(decoding: $0.data, as: UTF8.self).contains(lateReply)
            }
        }
        XCTAssertTrue(didAppendMidHTTP)
    }

    /// T4: Dirty output and `tickStreamingLoop` hitting `inFlightPanes` (including non-`syncPaneInternal`
    /// lock holders) must queue a follow-up drain that fires automatically on `unlockPane` without
    /// dropping dirty updates or downgrading an already queued `force: true`; an orphan `queuedSyncForce`
    /// must also never block a subsequent `syncPane(force: true)`.
    @MainActor
    func testDirtyOutputDuringInFlightSyncQueuesDrainWithoutDroppingOrDowngradingForce() async throws {
        let h = try await makeRepostHarness(repost: false, tag: "dirty_inflight")
        defer { h.coordinator.stop(); h.model.closeAll() }
        await sendPrompt(h, tag: "dirty_inflight")
        h.setScreen("Claude ready\n> fix the bug\n\n  First output.\n")
        _ = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)

        // Case 1: Lock pane as an external holder (like deliverPromptToBoundTopic), emit dirty output via
        // flushDirtyOutputPanes -> queues `false`, then unlockPane ALONE (no manual scheduleQueuedSyncDrain!)
        // must automatically drain the queued output.
        h.coordinator.topicStore.lockPane(h.pane.id, holder: "deliverPromptToBoundTopic")
        h.setScreen("Claude ready\n> fix the bug\n\n  First output.\n  Second output while locked.\n")
        h.coordinator.syncEngine.notifyBoundPaneOutputArrived(paneID: h.pane.id)
        await h.coordinator.syncEngine.flushDirtyOutputPanes()
        XCTAssertEqual(h.coordinator.topicStore.paneStates[h.pane.id]?.queuedSyncForce, false)

        // Case 2: Upgrade queuedSyncForce to true (e.g. Stop hook), then run BOTH flushDirtyOutputPanes
        // AND tickStreamingLoop while locked: queuedSyncForce must stay `true` (never downgraded to `false`).
        h.coordinator.syncEngine.syncPane(h.pane.id, force: true)
        XCTAssertEqual(h.coordinator.topicStore.paneStates[h.pane.id]?.queuedSyncForce, true)
        h.coordinator.syncEngine.notifyBoundPaneOutputArrived(paneID: h.pane.id)
        await h.coordinator.syncEngine.flushDirtyOutputPanes()
        await h.coordinator.syncEngine.tickStreamingLoop()
        XCTAssertEqual(h.coordinator.topicStore.paneStates[h.pane.id]?.queuedSyncForce, true, "Non-forced dirty flush or tick must never downgrade queued force=true")

        // Real unlockPane (without manually invoking scheduleQueuedSyncDrain) must drain automatically.
        h.coordinator.topicStore.unlockPane(h.pane.id)
        try await waitUntilCondition {
            h.messaging.patchedCards.contains {
                String(decoding: $0.data, as: UTF8.self).contains("Second output while locked.")
            }
        }

        // Case 3: Even if an orphan `queuedSyncForce == false` somehow existed while unlocked,
        // `syncPane(force: true)` must upgrade and schedule drain instead of returning early.
        h.coordinator.topicStore.paneStates[h.pane.id, default: FeishuPaneState()].queuedSyncForce = false
        h.setScreen("Claude ready\n> fix the bug\n\n  First output.\n  Second output while locked.\n  Third output after orphan.\n")
        h.coordinator.syncEngine.syncPane(h.pane.id, force: true)
        try await waitUntilCondition {
            h.messaging.patchedCards.contains {
                String(decoding: $0.data, as: UTF8.self).contains("Third output after orphan.")
            }
        }
    }

    /// T5: After a non-Ask `.blocked` prompt delivers a mention on the current tail card:
    /// - Staying `.blocked` with minor prompt/cursor text changes must NOT re-arm or spam reposts;
    /// - Dropping straight from `.blocked` to `.idle` (prompt dismissed/cancelled) must NOT spam a duplicate mention;
    /// - Resuming `.working` and finishing on that same card MUST re-arm completion tracking and repost.
    @MainActor
    func testNonAskBlockedResumeRearmsCompletionNotificationOnSameTailCard() async throws {
        let h = try await makeRepostHarness(repost: true, tag: "blocked_rearm")
        defer { h.coordinator.stop(); h.model.closeAll() }
        await sendPrompt(h, tag: "blocked_rearm")

        // Step 1: Enter non-Ask `.blocked` (e.g. Bash permission prompt) -> sends blocked alert and consumes pendingCompletionNotifyOpenID.
        h.setScreen("Claude ready\n> fix the bug\n\n  Requesting permission to run command.\n")
        h.pane.statuses[""] = ProgramStatus(id: "", state: 3, kind: 2, progress: -1, app: "claude", message: "permission")
        let rawBlocked = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)
        let blocked = try XCTUnwrap(rawBlocked)
        XCTAssertEqual(blocked.activityState, .blocked)
        XCTAssertNil(blocked.pendingCompletionNotifyOpenID)
        let blockedCardID = blocked.streamingMessageID
        let repliesAfterBlocked = h.messaging.repliedCards.count
        let deletesAfterBlocked = h.messaging.deletedMessageIDs.count

        // Negative control A: Still `.blocked` with slightly mutated text -> must NOT re-arm or repost again.
        h.setScreen("Claude ready\n> fix the bug\n\n  Requesting permission to run command.\n  Selected option 2.\n")
        let rawStillBlocked = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)
        let stillBlocked = try XCTUnwrap(rawStillBlocked)
        XCTAssertEqual(stillBlocked.activityState, .blocked)
        XCTAssertNil(stillBlocked.pendingCompletionNotifyOpenID, "Must not re-arm while still .blocked")
        XCTAssertEqual(h.messaging.repliedCards.count, repliesAfterBlocked, "Must not spam duplicate reposts while still .blocked")
        XCTAssertEqual(h.messaging.deletedMessageIDs.count, deletesAfterBlocked)

        // Negative control B: Dismissing prompt straight to `.idle` with prompt text disappearing -> must NOT spam a duplicate mention.
        // Use a completed transcript mock so `.idle` stays `.idle` instead of settling as `.working`.
        h.coordinator.transcriptExtractorProvider = { _ in
            (FeishuTrackATranscript(userPrompt: nil, assistantMarkdown: nil, turnState: .completed), Date())
        }
        h.pane.statuses[""] = ProgramStatus(id: "", state: 0, kind: 0, progress: -1, app: "claude", message: "")
        h.setScreen("Claude ready\n> fix the bug\n\n  Requesting permission to run command.\n")
        let rawCancelledIdle = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)
        let cancelledIdle = try XCTUnwrap(rawCancelledIdle)
        XCTAssertNil(cancelledIdle.pendingCompletionNotifyOpenID, "Dropping from .blocked directly to .idle must not spuriously re-arm")
        XCTAssertEqual(h.messaging.repliedCards.count, repliesAfterBlocked, "Dismissing .blocked prompt to .idle must not repost again")

        // Re-enter `.blocked` on a new prompt line to verify the real `.blocked -> .working -> Stop` path.
        h.coordinator.transcriptExtractorProvider = { _ in
            (FeishuTrackATranscript(userPrompt: nil, assistantMarkdown: nil, turnState: .streaming), Date())
        }
        await sendPrompt(h, tag: "blocked_rearm_2")
        h.pane.statuses[""] = ProgramStatus(id: "", state: 3, kind: 2, progress: -1, app: "claude", message: "permission")
        h.setScreen("Claude ready\n> fix the bug\n\n  Requesting permission to run command.\n  Second approval prompt.\n")
        let rawBlocked2 = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)
        let blocked2 = try XCTUnwrap(rawBlocked2)
        XCTAssertEqual(blocked2.activityState, .blocked)
        XCTAssertNil(blocked2.pendingCompletionNotifyOpenID)
        let blocked2CardID = blocked2.streamingMessageID

        // Step 2: User approves in terminal -> agent resumes working on the same tail card -> must re-arm pendingCompletionNotifyOpenID.
        h.pane.statuses[""] = ProgramStatus(id: "", state: 1, kind: 0, progress: -1, app: "claude", message: "working")
        h.setScreen("Claude ready\n> fix the bug\n\n  Requesting permission to run command.\n  Second approval prompt.\n  Command approved; applying fix now.\n")
        let rawResumed = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)
        let resumed = try XCTUnwrap(rawResumed)
        XCTAssertEqual(resumed.activityState, .working)
        XCTAssertEqual(resumed.pendingCompletionNotifyOpenID, "ou_owner_blocked_rearm", "Resuming from .blocked on the same tail card must re-arm completion mention")

        // Step 3: Turn finishes -> reposts final card with @mention.
        h.pane.statuses[""] = ProgramStatus(id: "", state: 2, kind: 0, progress: -1, app: "claude", message: "done")
        h.setScreen("Claude ready\n> fix the bug\n\n  Requesting permission to run command.\n  Second approval prompt.\n  Command approved; applying fix now.\n  All fixes verified.\n")
        XCTAssertTrue(h.coordinator.handleAgentHook(paneID: h.pane.id, agent: "claude", event: "Stop"))
        let rawDone = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)
        let done = try XCTUnwrap(rawDone)
        XCTAssertNil(done.pendingCompletionNotifyOpenID)
        XCTAssertTrue(h.messaging.deletedMessageIDs.contains(blocked2CardID))
        XCTAssertFalse(blockedCardID.isEmpty)
        let finalText = String(decoding: try XCTUnwrap(h.messaging.repliedCards.last?.data), as: UTF8.self)
        XCTAssertTrue(finalText.contains("All fixes verified."))
        XCTAssertTrue(finalText.contains("<at id=ou_owner_blocked_rearm></at>"))
    }

    /// T14: If Claude writes a non-final `progress` line mid-HTTP during the `Stop`-hook sync and then
    /// flushes the real final assistant reply ~30ms later, `postCompletionRecheck` must STILL fire
    /// (independent of mid-HTTP `hasTrackAFileChanged`) and patch the final reply onto the card.
    @MainActor
    func testStopHookWithMidHTTPProgressLineStillSchedulesPostCompletionRecheck() async throws {
        let initial = Self.claudeJSONLUserLine("Check logs")
            + Self.claudeJSONLAssistantToolLine(toolName: "Bash")
        let h = try await makeRealTrackAHarness(repost: true, tag: "stop_progress", initialJSONL: initial)
        defer { h.cleanup() }
        h.coordinator.syncEngine.minPatchInterval = 0.05
        h.coordinator.syncEngine.postCompletionRecheckDelay = 0.12

        let rawBinding = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: true)
        let binding = try XCTUnwrap(rawBinding)
        _ = await h.coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt-stop-prog",
            messageID: "om_stop_prog",
            rootID: binding.rootMessageID,
            parentID: binding.rootMessageID,
            chatID: "p2p_stop_prog",
            chatType: "p2p",
            senderOpenID: "ou_owner_stop_progress",
            text: "Check logs"
        )))
        _ = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)

        var wroteProgressMidHTTP = false
        let finalReply = "Final answer flushed AFTER mid-HTTP hook_progress line."
        h.messaging.onReplyCardInThread = { [jsonlURL = h.jsonlURL] _ in
            guard !wroteProgressMidHTTP else { return }
            wroteProgressMidHTTP = true
            let progressLine = #"{"type":"progress","timestamp":"2026-12-09T04:46:45.120Z","data":{"type":"hook_progress"}}"# + "\n"
            try? self.appendJSONL(progressLine, to: jsonlURL)
        }

        XCTAssertTrue(h.coordinator.handleAgentHook(paneID: h.pane.id, agent: "claude", event: "Stop"))
        try await waitUntilCondition {
            wroteProgressMidHTTP && h.coordinator.topicStore.binding(for: h.pane.id)?.pendingCompletionNotifyOpenID == nil
        }

        // Write final assistant reply 40ms later (after the immediate mid-HTTP drain already ran on `hook_progress`).
        try await Task.sleep(nanoseconds: 40_000_000)
        try appendJSONL(Self.claudeJSONLAssistantReplyLine(finalReply), to: h.jsonlURL)

        try await waitUntilCondition(timeoutSeconds: 2.5) {
            h.messaging.patchedCards.contains {
                String(decoding: $0.data, as: UTF8.self).contains(finalReply)
            }
        }
    }

    /// T15: If reading a tracked Track A file transiently fails (`offMainResult.trackALocation == nil`)
    /// during a sync pass, `syncPaneInternal` must NOT stamp the pre-checked disk stat as synced;
    /// once the file becomes readable again on a later tick, its new content must sync cleanly.
    @MainActor
    func testTransientTrackAReadFailureClearsSyncedSnapshotInsteadOfDroppingUpdate() async throws {
        let initial = Self.claudeJSONLUserLine("Read report")
            + Self.claudeJSONLAssistantToolLine(toolName: "Read")
        let h = try await makeRealTrackAHarness(repost: false, tag: "read_fail", initialJSONL: initial)
        defer { h.cleanup() }

        _ = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: true)
        XCTAssertNotNil(h.coordinator.topicStore.paneStates[h.pane.id]?.lastSyncedSnapshot?.trackAFileStamp)

        // Temporarily make the JSONL unreadable (chmod 000) while still stat-able so `currentRevision`
        // sees the file on disk but `FileHandle(forReadingFrom:)` fails inside `AgentTranscriptTailReader`.
        let finalReply = "Recovered after transient unreadable transcript."
        try appendJSONL(Self.claudeJSONLAssistantReplyLine(finalReply), to: h.jsonlURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: h.jsonlURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: h.jsonlURL.path) }

        await h.coordinator.syncEngine.tickStreamingLoop()
        XCTAssertNil(
            h.coordinator.topicStore.paneStates[h.pane.id]?.lastSyncedSnapshot,
            "Transient Track A read failure must clear lastSyncedSnapshot instead of stamping the unread file stat"
        )

        // Restore read permissions -> next tick must deliver the final reply without needing any file/PTY change.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: h.jsonlURL.path)
        try await Task.sleep(nanoseconds: 70_000_000)
        await h.coordinator.syncEngine.tickStreamingLoop()

        let delivered = h.messaging.patchedCards.contains {
            String(decoding: $0.data, as: UTF8.self).contains(finalReply)
        } || h.messaging.repliedCards.contains {
            String(decoding: $0.data, as: UTF8.self).contains(finalReply)
        }
        XCTAssertTrue(delivered, "Next tick after transient Track A read failure must deliver the pending reply")
    }

    // MARK: - Proactive Send Ordering & Background Task Wakeup Continuation

    private static func claudeJSONLTaskNotificationLine(
        summary: String = #"Background command "audit" completed (exit code 0)"#,
        timestamp: String = "2026-12-14T04:32:53.706Z"
    ) -> String {
        let xml = "<task-notification>\n<task-id>task1</task-id>\n<status>completed</status>\n<summary>\(summary)</summary>\n</task-notification>"
        let obj: [String: Any] = [
            "type": "user",
            "isSidechain": false,
            "timestamp": timestamp,
            "message": [
                "role": "user",
                "content": xml
            ]
        ]
        let data = try! JSONSerialization.data(withJSONObject: obj)
        return String(decoding: data, as: UTF8.self) + "\n"
    }

    /// Reproduces the single-turn scheduled task ordering bug: when `repostFinishedTurnCards` is on
    /// and the agent invokes `fugue feishu send` mid-turn into its own bound topic, the pre-send
    /// progress card must stay sealed in place ABOVE the proactive card (never recalled and moved
    /// after it), while post-send work and the closing summary open a fresh card BELOW the proactive card.
    @MainActor
    func testProactiveSendToBoundTopicSealsProgressCardAndPostsClosingSummaryAfterDeliverable() async throws {
        let h = try await makeRealTrackAHarness(repost: true, tag: "proactive_topic_order", initialJSONL: "")
        defer { h.cleanup() }

        let rawBound = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: true)
        let binding = try XCTUnwrap(rawBound)
        await sendPrompt(
            RepostHarness(
                messaging: h.messaging, model: h.model, coordinator: h.coordinator,
                pane: h.pane, binding: binding, setScreen: { _ in }
            ),
            tag: "proactive_topic_order"
        )
        try appendJSONL(
            Self.claudeJSONLUserLine("Run morning brief schedule")
                + Self.claudeJSONLAssistantToolLine(toolName: "Bash"),
            to: h.jsonlURL
        )
        // Progress card streams pre-send steps while agent is working.
        let rawWorking = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)
        let preSendProgressCardID = try XCTUnwrap(rawWorking?.streamingMessageID)
        XCTAssertEqual(rawWorking?.activityState, .working)

        // Mid-turn: agent calls `fugue feishu send` into the current bound topic.
        let sendResult = try await FeishuProactiveSendService.sendPayload(
            args: [
                "title": .string("Morning Brief 2026-12-14"),
                "text": .string("Today's top priority is shipping the fix.")
            ],
            paneID: h.pane.id,
            coordinator: h.coordinator
        )
        let deliverableCardID = try XCTUnwrap(sendResult["message_id"] as? String)

        // Post-send: agent commits logs and prints its closing summary, then Stop hook fires.
        let closingSummary = "I sent the 12-14 brief to the current topic and pushed git."
        try appendJSONL(
            Self.claudeJSONLAssistantToolLine(toolName: "Bash", timestamp: "2026-12-14T04:20:00.000Z")
                + Self.claudeJSONLAssistantReplyLine(closingSummary, timestamp: "2026-12-14T04:24:22.000Z"),
            to: h.jsonlURL
        )
        XCTAssertTrue(h.coordinator.handleAgentHook(paneID: h.pane.id, agent: "claude", event: "Stop"))
        try await waitUntilCondition {
            h.coordinator.topicStore.binding(for: h.pane.id)?.pendingCompletionNotifyOpenID == nil
                && h.messaging.repliedCards.contains { String(decoding: $0.data, as: UTF8.self).contains(closingSummary) }
        }

        // Pre-send progress card must NOT be recalled or overwritten with the closing summary.
        XCTAssertFalse(
            h.messaging.deletedMessageIDs.contains(preSendProgressCardID),
            "Pre-send progress card must stay sealed in place above the proactive deliverable, not be recalled"
        )
        let patchesOnPreSendCard = h.messaging.patchedCards.filter { $0.messageID == preSendProgressCardID }
        XCTAssertFalse(
            patchesOnPreSendCard.contains { String(decoding: $0.data, as: UTF8.self).contains(closingSummary) },
            "Post-send closing summary must never be written back into the pre-send card"
        )
        // Strict chronological order in the topic thread: pre-send progress -> deliverable -> closing summary.
        let nonDeletedThreadIDs = h.messaging.repliedCards
            .map(\.id)
            .filter { !h.messaging.deletedMessageIDs.contains($0) }
        let preIdx = try XCTUnwrap(nonDeletedThreadIDs.firstIndex(of: preSendProgressCardID))
        let delivIdx = try XCTUnwrap(nonDeletedThreadIDs.firstIndex(of: deliverableCardID))
        let closingCard = try XCTUnwrap(h.messaging.repliedCards.last {
            !h.messaging.deletedMessageIDs.contains($0.id)
                && String(decoding: $0.data, as: UTF8.self).contains(closingSummary)
        })
        let closingIdx = try XCTUnwrap(nonDeletedThreadIDs.firstIndex(of: closingCard.id))
        XCTAssertLessThan(preIdx, delivIdx, "Pre-send progress card must remain before deliverable")
        XCTAssertLessThan(delivIdx, closingIdx, "Closing summary card must appear after deliverable")
        let closingCardText = String(decoding: closingCard.data, as: UTF8.self)
        XCTAssertTrue(closingCardText.contains("<at id=ou_owner_proactive_topic_order></at>"))
        XCTAssertFalse(
            closingCardText.contains("Run morning brief schedule"),
            "Post-send closing card must not duplicate the pre-send prompt already sealed in the earlier card"
        )
    }

    /// Control test: `fugue feishu send` targeting an EXTERNAL chat (`--chat oc_other`) must NOT
    /// split the current topic or alter normal `repostFinishedTurnCards` behavior.
    @MainActor
    func testProactiveSendToExternalChatDoesNotSplitBoundTopicTurnCard() async throws {
        let h = try await makeRepostHarness(repost: true, tag: "proactive_external")
        defer { h.coordinator.stop(); h.model.closeAll() }
        await sendPrompt(h, tag: "proactive_external")
        h.setScreen("Claude ready\n> fix the bug\n\n  Working before external send.\n")
        let rawWorking = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)
        let progressCardID = try XCTUnwrap(rawWorking?.streamingMessageID)

        _ = try await FeishuProactiveSendService.sendPayload(
            args: [
                "chat_id": .string("oc_completely_different_chat"),
                "text": .string("External notification")
            ],
            paneID: h.pane.id,
            coordinator: h.coordinator
        )

        h.setScreen("Claude ready\n> fix the bug\n\n  Working before external send.\n  Finished local work.\n")
        XCTAssertTrue(h.coordinator.handleAgentHook(paneID: h.pane.id, agent: "claude", event: "Stop"))
        _ = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)

        // Normal repost still runs because the proactive send did not enter this thread.
        XCTAssertEqual(h.messaging.deletedMessageIDs, [progressCardID])
        let finalCard = try XCTUnwrap(h.messaging.repliedCards.last)
        let finalText = String(decoding: finalCard.data, as: UTF8.self)
        XCTAssertTrue(finalText.contains("Working before external send."))
        XCTAssertTrue(finalText.contains("Finished local work."))
        XCTAssertTrue(finalText.contains("<at id=ou_owner_proactive_external></at>"))
    }

    /// When an agent calls `fugue feishu send` into its bound topic and immediately finishes the turn
    /// with ZERO additional output, Fugue must seal the pre-send card and consume completion tracking
    /// without posting an empty `(Waiting for agent terminal output…)` placeholder card.
    @MainActor
    func testProactiveSendFollowedByImmediateStopWithoutOutputDoesNotPostEmptyPlaceholderCard() async throws {
        let h = try await makeRealTrackAHarness(repost: true, tag: "proactive_silent_finish", initialJSONL: "")
        defer { h.cleanup() }

        let rawBound = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: true)
        let binding = try XCTUnwrap(rawBound)
        await sendPrompt(
            RepostHarness(
                messaging: h.messaging, model: h.model, coordinator: h.coordinator,
                pane: h.pane, binding: binding, setScreen: { _ in }
            ),
            tag: "proactive_silent_finish"
        )
        try appendJSONL(
            Self.claudeJSONLUserLine("Send report and stop")
                + Self.claudeJSONLAssistantToolLine(toolName: "Bash"),
            to: h.jsonlURL
        )
        let rawWorking = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)
        let preSendProgressCardID = try XCTUnwrap(rawWorking?.streamingMessageID)

        let sendResult = try await FeishuProactiveSendService.sendPayload(
            args: [
                "title": .string("Report"),
                "text": .string("All done.")
            ],
            paneID: h.pane.id,
            coordinator: h.coordinator
        )
        let deliverableID = try XCTUnwrap(sendResult["message_id"] as? String)
        let replyCountAfterSend = h.messaging.repliedCards.count

        // Turn stops immediately with no extra assistant lines after the proactive send.
        XCTAssertTrue(h.coordinator.handleAgentHook(paneID: h.pane.id, agent: "claude", event: "Stop"))
        _ = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)

        XCTAssertFalse(h.messaging.deletedMessageIDs.contains(preSendProgressCardID))
        XCTAssertNil(h.coordinator.topicStore.binding(for: h.pane.id)?.pendingCompletionNotifyOpenID)
        XCTAssertEqual(h.messaging.repliedCards.count, replyCountAfterSend, "Must not post an empty placeholder card after proactive send")
        XCTAssertEqual(h.messaging.repliedCards.last?.id, deliverableID)
    }

    /// Flat group layout: `fugue feishu send` inheriting the bound flat group must also seal the
    /// pre-send card in place so it is never recalled and moved below the proactive card.
    @MainActor
    func testProactiveSendToBoundFlatGroupSealsProgressCardInPlace() async throws {
        let messaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let pane = try XCTUnwrap(model.newTab(cwd: "/tmp", command: .testAgent(), label: "Claude Code"))
        pane.title = "claude"
        try await waitForProcess(in: pane)
        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: messaging, modelsProvider: { [model] })
        defer { coordinator.stop(); model.closeAll() }
        coordinator.idleCompletionSettleInterval = 60

        var screenText = "Claude ready\n> send update\n\n  Preparing update...\n"
        coordinator.terminalCaptureProvider = { _ in screenText }
        coordinator.transcriptExtractorProvider = { _ in
            (transcript: FeishuTrackATranscript(userPrompt: nil, assistantMarkdown: nil, thinkingPreview: nil, recentTools: [], narrationSteps: [], totalToolCount: 0, turnState: .streaming), modifiedAt: Date())
        }
        var prefs = FeishuBridgePreferences(
            enabled: true, appID: "cli_flat_pro", appSecret: "sec_flat_pro", targetID: "oc_flat_pro",
            receiveIDType: .chatID, allowInboundControl: true, ownerOpenID: "ou_owner_flat_pro"
        )
        prefs.groupSessionLayout = .flat
        prefs.repostFinishedTurnCards = true
        coordinator.setPreferences(prefs)

        let rawBound = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        let binding = try XCTUnwrap(rawBound)
        XCTAssertEqual(binding.activeLayout, .flat)

        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_flat_pro",
            messageID: "om_flat_prompt",
            rootID: nil,
            parentID: nil,
            chatID: "oc_flat_pro",
            chatType: "group",
            senderOpenID: "ou_owner_flat_pro",
            text: "send update"
        )))
        let rawWorking = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: false)
        let preSendCardID = try XCTUnwrap(rawWorking?.streamingMessageID)

        let sendResult = try await FeishuProactiveSendService.sendPayload(
            args: [
                "title": .string("Daily Digest"),
                "text": .string("Digest body")
            ],
            paneID: pane.id,
            coordinator: coordinator
        )
        let deliverableID = try XCTUnwrap(sendResult["message_id"] as? String)

        screenText = "Claude ready\n> send update\n\n  Preparing update...\n  Sent the daily digest.\n"
        XCTAssertTrue(coordinator.handleAgentHook(paneID: pane.id, agent: "claude", event: "Stop"))
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: false)

        XCTAssertFalse(messaging.deletedMessageIDs.contains(preSendCardID))
        let livePostedIDs = messaging.postedCards.map(\.id).filter { !messaging.deletedMessageIDs.contains($0) }
        let preIdx = try XCTUnwrap(livePostedIDs.firstIndex(of: preSendCardID))
        let delivIdx = try XCTUnwrap(livePostedIDs.firstIndex(of: deliverableID))
        let closingCard = try XCTUnwrap(messaging.postedCards.last {
            !messaging.deletedMessageIDs.contains($0.id)
                && String(decoding: $0.data, as: UTF8.self).contains("Sent the daily digest.")
        })
        let closingIdx = try XCTUnwrap(livePostedIDs.firstIndex(of: closingCard.id))
        XCTAssertLessThan(preIdx, delivIdx)
        XCTAssertLessThan(delivIdx, closingIdx)
        XCTAssertTrue(String(decoding: closingCard.data, as: UTF8.self).contains("<at id=ou_owner_flat_pro></at>"))
    }

    /// Reproduces the `NoteBook 每周巡检报告` background-task ordering bug:
    /// Turn 1 starts a background command and finishes with Stop hook #1 -> card1 gets `@mention`.
    /// Later `<task-notification>` wakes the agent -> agent calls `fugue feishu send` for report + comparison
    /// -> agent outputs its final summary and triggers Stop hook #2.
    /// card1 must stay untouched at Turn 1, and the final summary must be posted AFTER the reports with a fresh `@mention`.
    @MainActor
    func testBackgroundTaskNotificationWakeupWithProactiveSendKeepsTurnOneUntouchedAndPostsFinalSummaryAfterReports() async throws {
        let h = try await makeRealTrackAHarness(repost: true, tag: "bg_audit_order", initialJSONL: "")
        defer { h.cleanup() }
        h.coordinator.syncEngine.postCompletionRecheckDelay = 0

        let rawBound = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: true)
        let binding = try XCTUnwrap(rawBound)
        await sendPrompt(
            RepostHarness(
                messaging: h.messaging, model: h.model, coordinator: h.coordinator,
                pane: h.pane, binding: binding, setScreen: { _ in }
            ),
            tag: "bg_audit_order"
        )
        try appendJSONL(
            Self.claudeJSONLUserLine("Run the weekly check in background")
                + Self.claudeJSONLAssistantToolLine(toolName: "Bash", timestamp: "2026-12-14T04:30:22.000Z")
                + Self.claudeJSONLAssistantReplyLine("等待后台任务完成通知。", timestamp: "2026-12-14T04:30:38.508Z"),
            to: h.jsonlURL
        )
        _ = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)

        // Turn 1 ends after starting the background command -> Stop hook #1 reposts card1 with @mention.
        XCTAssertTrue(h.coordinator.handleAgentHook(paneID: h.pane.id, agent: "claude", event: "Stop"))
        try await waitUntilCondition {
            h.coordinator.topicStore.binding(for: h.pane.id)?.pendingCompletionNotifyOpenID == nil
                && !h.messaging.deletedMessageIDs.isEmpty
        }
        let turn1CardID = try XCTUnwrap(h.coordinator.topicStore.binding(for: h.pane.id)?.streamingMessageID)
        let turn1CardBeforeWakeup = try XCTUnwrap(h.messaging.repliedCards.last { $0.id == turn1CardID })
        XCTAssertTrue(String(decoding: turn1CardBeforeWakeup.data, as: UTF8.self).contains("等待后台任务完成通知。"))

        // Background command completes -> `<task-notification>` wakes Claude up and it runs tools.
        try appendJSONL(
            Self.claudeJSONLTaskNotificationLine()
                + Self.claudeJSONLAssistantToolLine(toolName: "Bash", timestamp: "2026-12-14T04:32:56.392Z"),
            to: h.jsonlURL
        )
        _ = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)

        // Agent sends report.md and comparison via `fugue feishu send`.
        let reportRes = try await FeishuProactiveSendService.sendPayload(
            args: ["text": .string("**NoteBook 巡检报告** 抽样 40 个页面")],
            paneID: h.pane.id,
            coordinator: h.coordinator
        )
        let reportID = try XCTUnwrap(reportRes["message_id"] as? String)
        let compareRes = try await FeishuProactiveSendService.sendPayload(
            args: ["text": .string("对比上期（12-07）：失败比例 13.0%→12.0%")],
            paneID: h.pane.id,
            coordinator: h.coordinator
        )
        let compareID = try XCTUnwrap(compareRes["message_id"] as? String)

        // Agent prints final summary and triggers Stop hook #2.
        let finalSummary = "本周巡检报告已跑完，我已把 report.md 原样发到飞书，也发了和上期的对比。"
        try appendJSONL(
            Self.claudeJSONLAssistantReplyLine(finalSummary, timestamp: "2026-12-14T04:33:11.182Z"),
            to: h.jsonlURL
        )
        XCTAssertTrue(h.coordinator.handleAgentHook(paneID: h.pane.id, agent: "claude", event: "Stop"))
        try await waitUntilCondition {
            h.messaging.repliedCards.contains { String(decoding: $0.data, as: UTF8.self).contains(finalSummary) }
        }

        // Turn 1 card must NEVER have been overwritten with the 12:33 final summary.
        let patchesToTurn1 = h.messaging.patchedCards.filter { $0.messageID == turn1CardID }
        XCTAssertFalse(
            patchesToTurn1.contains { String(decoding: $0.data, as: UTF8.self).contains(finalSummary) },
            "Turn 1 card must not be patched with post-wakeup summary"
        )
        let liveIDs = h.messaging.repliedCards.map(\.id).filter { !h.messaging.deletedMessageIDs.contains($0) }
        let turn1Idx = try XCTUnwrap(liveIDs.firstIndex(of: turn1CardID))
        let reportIdx = try XCTUnwrap(liveIDs.firstIndex(of: reportID))
        let compareIdx = try XCTUnwrap(liveIDs.firstIndex(of: compareID))
        let finalCard = try XCTUnwrap(h.messaging.repliedCards.last {
            !h.messaging.deletedMessageIDs.contains($0.id)
                && String(decoding: $0.data, as: UTF8.self).contains(finalSummary)
        })
        let finalIdx = try XCTUnwrap(liveIDs.firstIndex(of: finalCard.id))
        XCTAssertLessThan(turn1Idx, reportIdx)
        XCTAssertLessThan(reportIdx, compareIdx)
        XCTAssertLessThan(compareIdx, finalIdx, "Final summary must appear AFTER report and comparison cards")
        XCTAssertTrue(String(decoding: finalCard.data, as: UTF8.self).contains("<at id=ou_owner_bg_audit_order></at>"))
    }

    /// Variant of the background-task bug where `fugue feishu send` runs right after `<task-notification>`
    /// BEFORE any periodic sync tick runs: Turn 1's completed card must still remain untouched, and
    /// the post-send summary must still open a brand-new card after the reports with a fresh `@mention`.
    @MainActor
    func testBackgroundTaskNotificationWakeupWithProactiveSendBeforeAnySyncTickDoesNotOverwritePriorCompletedCard() async throws {
        let h = try await makeRealTrackAHarness(repost: true, tag: "bg_audit_fast_send", initialJSONL: "")
        defer { h.cleanup() }
        h.coordinator.syncEngine.postCompletionRecheckDelay = 0

        let rawBound = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: true)
        let binding = try XCTUnwrap(rawBound)
        await sendPrompt(
            RepostHarness(
                messaging: h.messaging, model: h.model, coordinator: h.coordinator,
                pane: h.pane, binding: binding, setScreen: { _ in }
            ),
            tag: "bg_audit_fast_send"
        )
        try appendJSONL(
            Self.claudeJSONLUserLine("Run weekly recall audit")
                + Self.claudeJSONLAssistantToolLine(toolName: "Bash", timestamp: "2026-12-14T04:30:22.000Z")
                + Self.claudeJSONLAssistantReplyLine("等待后台任务完成通知。", timestamp: "2026-12-14T04:30:38.508Z"),
            to: h.jsonlURL
        )
        _ = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)
        XCTAssertTrue(h.coordinator.handleAgentHook(paneID: h.pane.id, agent: "claude", event: "Stop"))
        try await waitUntilCondition {
            h.coordinator.topicStore.binding(for: h.pane.id)?.pendingCompletionNotifyOpenID == nil
                && !h.messaging.deletedMessageIDs.isEmpty
        }
        let turn1CardID = try XCTUnwrap(h.coordinator.topicStore.binding(for: h.pane.id)?.streamingMessageID)
        let patchesBeforeWakeup = h.messaging.patchedCards.count

        // `<task-notification>` + tool call land, and agent calls `fugue feishu send` BEFORE any sync tick!
        try appendJSONL(
            Self.claudeJSONLTaskNotificationLine()
                + Self.claudeJSONLAssistantToolLine(toolName: "Bash", timestamp: "2026-12-14T04:32:58.000Z"),
            to: h.jsonlURL
        )
        let reportRes = try await FeishuProactiveSendService.sendPayload(
            args: ["text": .string("Recall audit report body")],
            paneID: h.pane.id,
            coordinator: h.coordinator
        )
        let reportID = try XCTUnwrap(reportRes["message_id"] as? String)

        let finalSummary = "Audit finished and sent."
        try appendJSONL(
            Self.claudeJSONLAssistantReplyLine(finalSummary, timestamp: "2026-12-14T04:33:11.000Z"),
            to: h.jsonlURL
        )
        XCTAssertTrue(h.coordinator.handleAgentHook(paneID: h.pane.id, agent: "claude", event: "Stop"))
        try await waitUntilCondition {
            h.messaging.repliedCards.contains { String(decoding: $0.data, as: UTF8.self).contains(finalSummary) }
        }

        let patchesAfterWakeupOnTurn1 = h.messaging.patchedCards.dropFirst(patchesBeforeWakeup).filter { $0.messageID == turn1CardID }
        XCTAssertTrue(
            patchesAfterWakeupOnTurn1.isEmpty,
            "Prior completed Turn 1 card must never be patched during or after post-wakeup proactive send"
        )
        let liveIDs = h.messaging.repliedCards.map(\.id).filter { !h.messaging.deletedMessageIDs.contains($0) }
        let turn1Idx = try XCTUnwrap(liveIDs.firstIndex(of: turn1CardID))
        let reportIdx = try XCTUnwrap(liveIDs.firstIndex(of: reportID))
        let finalCard = try XCTUnwrap(h.messaging.repliedCards.last {
            !h.messaging.deletedMessageIDs.contains($0.id)
                && String(decoding: $0.data, as: UTF8.self).contains(finalSummary)
        })
        let finalIdx = try XCTUnwrap(liveIDs.firstIndex(of: finalCard.id))
        XCTAssertLessThan(turn1Idx, reportIdx)
        XCTAssertLessThan(reportIdx, finalIdx)
        XCTAssertTrue(String(decoding: finalCard.data, as: UTF8.self).contains("<at id=ou_owner_bg_audit_fast_send></at>"))
    }

    /// Background-task wakeup WITHOUT `fugue feishu send`: when Turn 1 already completed and delivered
    /// its `@mention`, a later `<task-notification>` wakeup followed by Stop hook #2 must open a
    /// brand-new card with its own `@mention` rather than silently patching Turn 1's old card.
    @MainActor
    func testBackgroundTaskNotificationWakeupWithoutProactiveSendOpensFreshCardAndMentionsOnSecondStop() async throws {
        let h = try await makeRealTrackAHarness(repost: true, tag: "bg_no_send", initialJSONL: "")
        defer { h.cleanup() }
        h.coordinator.syncEngine.postCompletionRecheckDelay = 0

        let rawBound = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: true)
        let binding = try XCTUnwrap(rawBound)
        await sendPrompt(
            RepostHarness(
                messaging: h.messaging, model: h.model, coordinator: h.coordinator,
                pane: h.pane, binding: binding, setScreen: { _ in }
            ),
            tag: "bg_no_send"
        )
        try appendJSONL(
            Self.claudeJSONLUserLine("Start slow build in background")
                + Self.claudeJSONLAssistantReplyLine("Started build in background; waiting for notification.", timestamp: "2026-12-14T04:30:38.000Z"),
            to: h.jsonlURL
        )
        _ = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)
        XCTAssertTrue(h.coordinator.handleAgentHook(paneID: h.pane.id, agent: "claude", event: "Stop"))
        try await waitUntilCondition {
            h.coordinator.topicStore.binding(for: h.pane.id)?.pendingCompletionNotifyOpenID == nil
                && !h.messaging.deletedMessageIDs.isEmpty
        }
        let turn1CardID = try XCTUnwrap(h.coordinator.topicStore.binding(for: h.pane.id)?.streamingMessageID)
        let patchesBeforeWakeup = h.messaging.patchedCards.count

        // Background build completes -> `<task-notification>` + final reply + Stop hook #2.
        let wakeupReply = "Background build succeeded with 0 errors."
        try appendJSONL(
            Self.claudeJSONLTaskNotificationLine(summary: "Background build completed (exit code 0)")
                + Self.claudeJSONLAssistantReplyLine(wakeupReply, timestamp: "2026-12-14T04:35:00.000Z"),
            to: h.jsonlURL
        )
        XCTAssertTrue(h.coordinator.handleAgentHook(paneID: h.pane.id, agent: "claude", event: "Stop"))
        try await waitUntilCondition {
            h.messaging.repliedCards.contains { String(decoding: $0.data, as: UTF8.self).contains(wakeupReply) }
        }

        // Turn 1 card was not patched with the wakeup reply; a brand-new card was sent with @mention.
        let newPatches = h.messaging.patchedCards.dropFirst(patchesBeforeWakeup)
        XCTAssertFalse(newPatches.contains { $0.messageID == turn1CardID && String(decoding: $0.data, as: UTF8.self).contains(wakeupReply) })
        let wakeupCard = try XCTUnwrap(h.messaging.repliedCards.last {
            String(decoding: $0.data, as: UTF8.self).contains(wakeupReply)
        })
        XCTAssertNotEqual(wakeupCard.id, turn1CardID)
        let wakeupText = String(decoding: wakeupCard.data, as: UTF8.self)
        XCTAssertTrue(wakeupText.contains("<at id=ou_owner_bg_no_send></at>"))
        XCTAssertFalse(wakeupText.contains("Start slow build in background"), "Continuation card must only show post-wakeup output")
    }

    /// When post-send work runs across multiple sync ticks (streaming into a post-send card) and then
    /// finishes with `repostFinishedTurnCards = true`, ONLY the post-send card is reposted/recalled;
    /// the pre-send card stays sealed above the proactive deliverable and is never recalled.
    @MainActor
    func testProactiveSendPostSendStreamingCardRepostsWithoutTouchingSealedPreSendCard() async throws {
        let h = try await makeRealTrackAHarness(repost: true, tag: "proactive_post_stream", initialJSONL: "")
        defer { h.cleanup() }
        h.coordinator.syncEngine.postCompletionRecheckDelay = 0

        let rawBound = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: true)
        let binding = try XCTUnwrap(rawBound)
        await sendPrompt(
            RepostHarness(
                messaging: h.messaging, model: h.model, coordinator: h.coordinator,
                pane: h.pane, binding: binding, setScreen: { _ in }
            ),
            tag: "proactive_post_stream"
        )
        try appendJSONL(
            Self.claudeJSONLUserLine("Run radar schedule")
                + Self.claudeJSONLAssistantToolLine(toolName: "Bash", timestamp: "2026-12-14T05:01:00.000Z"),
            to: h.jsonlURL
        )
        let rawWorking = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)
        let preSendCardID = try XCTUnwrap(rawWorking?.streamingMessageID)

        let sendRes = try await FeishuProactiveSendService.sendPayload(
            args: [
                "title": .string("Radar W51"),
                "text": .string("Full radar issue content")
            ],
            paneID: h.pane.id,
            coordinator: h.coordinator
        )
        let deliverableID = try XCTUnwrap(sendRes["message_id"] as? String)

        // Post-send work streams across an intermediate working tick BEFORE Stop hook fires.
        try appendJSONL(
            Self.claudeJSONLAssistantToolLine(toolName: "Bash", timestamp: "2026-12-14T05:14:15.000Z"),
            to: h.jsonlURL
        )
        let rawPostWorking = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)
        let postSendProgressCardID = try XCTUnwrap(rawPostWorking?.streamingMessageID)
        XCTAssertNotEqual(postSendProgressCardID, preSendCardID)

        let summary = "W51 is out and pushed."
        try appendJSONL(
            Self.claudeJSONLAssistantReplyLine(summary, timestamp: "2026-12-14T05:14:35.000Z"),
            to: h.jsonlURL
        )
        XCTAssertTrue(h.coordinator.handleAgentHook(paneID: h.pane.id, agent: "claude", event: "Stop"))
        try await waitUntilCondition {
            h.coordinator.topicStore.binding(for: h.pane.id)?.pendingCompletionNotifyOpenID == nil
                && h.messaging.repliedCards.contains { String(decoding: $0.data, as: UTF8.self).contains(summary) }
        }

        XCTAssertFalse(h.messaging.deletedMessageIDs.contains(preSendCardID), "Pre-send card must never be recalled")
        XCTAssertTrue(h.messaging.deletedMessageIDs.contains(postSendProgressCardID), "Only the post-send progress card is reposted/recalled")
        let liveIDs = h.messaging.repliedCards.map(\.id).filter { !h.messaging.deletedMessageIDs.contains($0) }
        let preIdx = try XCTUnwrap(liveIDs.firstIndex(of: preSendCardID))
        let delivIdx = try XCTUnwrap(liveIDs.firstIndex(of: deliverableID))
        let finalCard = try XCTUnwrap(h.messaging.repliedCards.last {
            !h.messaging.deletedMessageIDs.contains($0.id) && String(decoding: $0.data, as: UTF8.self).contains(summary)
        })
        let finalIdx = try XCTUnwrap(liveIDs.firstIndex(of: finalCard.id))
        XCTAssertLessThan(preIdx, delivIdx)
        XCTAssertLessThan(delivIdx, finalIdx)
        XCTAssertTrue(String(decoding: finalCard.data, as: UTF8.self).contains("<at id=ou_owner_proactive_post_stream></at>"))
    }

    @MainActor
    func testTargetsBoundConversationPrecision() {
        var prefs = FeishuBridgePreferences(
            enabled: true, appID: "cli_t", appSecret: "sec_t", targetID: "ou_owner_t",
            receiveIDType: .openID, allowInboundControl: true, ownerOpenID: "ou_owner_t"
        )
        var topicBinding = FeishuTopicBinding(
            paneID: UUID(),
            blockID: "block:test",
            rootMessageID: "om_root_topic",
            streamingMessageID: "om_seg_1",
            workspaceName: "ws",
            tabTitle: "tab",
            agentName: "Claude Code",
            displayPath: "/tmp",
            activityState: .working,
            lastSignature: "",
            lastUpdatedAt: Date(),
            chatID: "oc_sched_group",
            chatType: "group"
        )
        topicBinding.recordRootThread(messageID: "om_root_topic", chatID: "oc_sched_group", chatType: "group", layout: .topic)

        XCTAssertTrue(FeishuProactiveSendService.targetsBoundConversation(
            resolution: .init(mode: .reply(messageID: "om_root_topic", inThread: true), resolvedChatID: "oc_sched_group", resolvedReceiveIDType: "chat_id"),
            binding: topicBinding,
            preferences: prefs
        ))
        XCTAssertFalse(FeishuProactiveSendService.targetsBoundConversation(
            resolution: .init(mode: .topLevel(receiveID: "oc_sched_group", receiveIDType: "chat_id"), resolvedChatID: "oc_sched_group", resolvedReceiveIDType: "chat_id"),
            binding: topicBinding,
            preferences: prefs
        ), "Top-level message in group does not enter the topic thread")
        XCTAssertFalse(FeishuProactiveSendService.targetsBoundConversation(
            resolution: .init(mode: .topLevel(receiveID: "oc_other_group", receiveIDType: "chat_id"), resolvedChatID: "oc_other_group", resolvedReceiveIDType: "chat_id"),
            binding: topicBinding,
            preferences: prefs
        ))
        XCTAssertFalse(FeishuProactiveSendService.targetsBoundConversation(
            resolution: .init(mode: .reply(messageID: "om_unrelated", inThread: true), resolvedChatID: nil, resolvedReceiveIDType: nil),
            binding: topicBinding,
            preferences: prefs
        ))

        prefs.groupSessionLayout = .flat
        var flatBinding = topicBinding
        flatBinding.rootMessageID = "om_root_flat"
        flatBinding.chatID = "oc_flat_1"
        flatBinding.recordRootThread(messageID: "om_root_flat", chatID: "oc_flat_1", chatType: "group", layout: .flat)

        XCTAssertTrue(FeishuProactiveSendService.targetsBoundConversation(
            resolution: .init(mode: .topLevel(receiveID: "oc_flat_1", receiveIDType: "chat_id"), resolvedChatID: "oc_flat_1", resolvedReceiveIDType: "chat_id"),
            binding: flatBinding,
            preferences: prefs
        ))
        XCTAssertFalse(FeishuProactiveSendService.targetsBoundConversation(
            resolution: .init(mode: .topLevel(receiveID: "oc_flat_2", receiveIDType: "chat_id"), resolvedChatID: "oc_flat_2", resolvedReceiveIDType: "chat_id"),
            binding: flatBinding,
            preferences: prefs
        ))
        XCTAssertTrue(FeishuProactiveSendService.targetsBoundConversation(
            resolution: .init(mode: .reply(messageID: "om_seg_1", inThread: false), resolvedChatID: "oc_flat_1", resolvedReceiveIDType: "chat_id"),
            binding: flatBinding,
            preferences: prefs
        ))
    }
}
