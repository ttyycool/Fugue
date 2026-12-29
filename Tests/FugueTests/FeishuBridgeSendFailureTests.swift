import FugueCodingAgents
import XCTest
@testable import Fugue
import FugueTestDefaults

/// Card sends that fail: what `MockFeishuMessaging` can inject, and how the sync engine recovers.
final class FeishuBridgeSendFailureTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = TestDefaults.name("fugue-feishu-send-failure-tests-" + UUID().uuidString)
        defaults = TestDefaults.suite(suiteName)
    }

    override func tearDown() {
        if let suiteName {
            UserDefaults.standard.removeTestSuite(named: suiteName)
        }
        super.tearDown()
    }

    // MARK: - Failure injection

    func testMockMessagingFailsTheChosenSends() async throws {
        let messaging = MockFeishuMessaging()
        let prefs = FeishuBridgePreferences(enabled: true, appID: "cli_mock", appSecret: "sec_mock", targetID: "ou_mock")
        let card = Data("{}".utf8)

        // The Nth call: the second patch of one card fails once, with the default rejection.
        messaging.failSend(.patch, messageID: "om_a", call: 2)
        try await messaging.patchCard(messageID: "om_a", cardData: card, preferences: prefs)
        try await messaging.patchCard(messageID: "om_b", cardData: card, preferences: prefs)
        do {
            try await messaging.patchCard(messageID: "om_a", cardData: card, preferences: prefs)
            XCTFail("The second patch of om_a should fail")
        } catch {
            XCTAssertEqual(error as? FeishuBridgeError, MockFeishuMessaging.rejection)
        }
        try await messaging.patchCard(messageID: "om_a", cardData: card, preferences: prefs)
        XCTAssertEqual(messaging.patchedCards.map(\.messageID), ["om_a", "om_b", "om_a"], "A failed patch is not recorded as sent")
        XCTAssertEqual(messaging.attemptCount(.patch, messageID: "om_a"), 3)
        XCTAssertEqual(messaging.failedSends.count, 1)

        // A given error, for every call until cleared; a failed send uses up no message ID.
        messaging.failSend(.reply, times: nil, with: MockFeishuMessaging.rateLimit)
        for _ in 0..<3 {
            do {
                _ = try await messaging.replyCardInThread(rootMessageID: "om_root", cardData: card, preferences: prefs)
                XCTFail("Replies should fail while the rule stands")
            } catch {
                XCTAssertEqual(error as? FeishuBridgeError, MockFeishuMessaging.rateLimit)
            }
        }
        XCTAssertTrue(messaging.repliedCards.isEmpty)
        messaging.clearSendFailures()
        let replyID = try await messaging.replyCardInThread(rootMessageID: "om_root", cardData: card, preferences: prefs)
        XCTAssertEqual(replyID, "om_seg_1")

        // A new message, twice in a row.
        messaging.failSend(.post, times: 2, with: URLError(.timedOut))
        for _ in 0..<2 {
            do {
                _ = try await messaging.postCard(cardData: card, preferences: prefs, receiveIDOverride: nil, receiveIDTypeOverride: nil)
                XCTFail("Posts should fail twice")
            } catch {
                XCTAssertEqual((error as? URLError)?.code, .timedOut)
            }
        }
        let rootID = try await messaging.postCard(cardData: card, preferences: prefs, receiveIDOverride: nil, receiveIDTypeOverride: nil)
        XCTAssertEqual(rootID, "om_root_1")
        XCTAssertEqual(messaging.attemptCount(.post), 3)
    }

    // MARK: - Sync engine recovery

    private struct Harness {
        let model: WorkspaceModel
        let pane: TerminalPane
        let messaging: MockFeishuMessaging
        let coordinator: FeishuBridgeCoordinator
        let setLines: ([String]) -> Void
        let setScreen: (String) -> Void
    }

    private static let idleScreen = "Antigravity CLI 1.5.10\n"
    private static let workingScreen = [
        "● Bash(swift test) (ctrl+o to expand)",
        "⢿  Running swift test in worktree...",
        "────────────────────────────────────────────────────────────",
        ">",
        "────────────────────────────────────────────────────────────",
        "esc to cancel                                   auto · Claude Opus 5.5 · high"
    ].joined(separator: "\n")

    /// An agent pane bound to a topic: root `om_root_1` and its first output card `om_seg_1`.
    @MainActor
    private func makeBoundHarness() async throws -> Harness {
        let messaging = MockFeishuMessaging()
        messaging.identityToReturn = FeishuBotIdentity(botName: "Fugue", botOpenID: "ou_bot_failure")
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let pane = try XCTUnwrap(model.newTab(cwd: "/tmp", command: .testAgent("agy")))
        pane.title = "Antigravity"
        try await waitForProcess(in: pane)
        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: messaging, modelsProvider: { [model] })
        var screen = Self.idleScreen
        var lines: [String]? = nil
        coordinator.terminalCaptureProvider = { _ in screen }
        coordinator.trackAStreamLinesProvider = { _ in lines }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_failure",
            appSecret: "sec_failure",
            targetID: "ou_owner_failure",
            receiveIDType: .openID,
            allowInboundControl: true,
            ownerOpenID: "ou_owner_failure"
        ))
        let bound = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        XCTAssertEqual(bound?.rootMessageID, "om_root_1")
        XCTAssertEqual(messaging.repliedCards.map(\.id), ["om_seg_1"])
        return Harness(
            model: model, pane: pane, messaging: messaging, coordinator: coordinator,
            setLines: { lines = $0 }, setScreen: { screen = $0 }
        )
    }

    /// One pass of the kind the output observer and the watchdog run, with the per-card patch
    /// interval out of the way. Returns the error the pass threw, if any.
    @MainActor
    @discardableResult
    private func unforcedPass(_ h: Harness) async -> Error? {
        h.coordinator.topicStore.paneStates[h.pane.id]?.lastPatchTime = .distantPast
        do {
            _ = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: false, allowCreateTopic: false)
            return nil
        } catch {
            return error
        }
    }

    private static func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

    @MainActor
    func testFailingPatchIsNotRetriedOnEveryPass() async throws {
        let h = try await makeBoundHarness()
        defer { h.coordinator.stop(); h.model.closeAll() }
        h.messaging.failSend(.patch, messageID: "om_seg_1", times: nil)

        h.setScreen(Self.workingScreen)
        h.setLines(["> 检查构建", "", "● Bash(swift build)"])
        let firstError = await unforcedPass(h)
        XCTAssertEqual(firstError as? FeishuBridgeError, MockFeishuMessaging.rejection)
        XCTAssertEqual(h.messaging.attemptCount(.patch, messageID: "om_seg_1"), 1)

        // Output keeps arriving, so passes follow each other at the debounce rate.
        for step in 0..<5 {
            h.setLines(["> 检查构建", "", "● Bash(swift build)", "  step \(step)"])
            await unforcedPass(h)
        }
        XCTAssertEqual(h.messaging.attemptCount(.patch, messageID: "om_seg_1"), 1, "A failed patch waits for its backoff")
        let failure = try XCTUnwrap(h.coordinator.topicStore.paneStates[h.pane.id]?.sendFailure)
        XCTAssertEqual(failure.cardID, "om_seg_1")
        XCTAssertGreaterThan(failure.retryAt, Date())

        // A forced sync (the tab menu, an inbound message) does not wait.
        _ = try? await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)
        XCTAssertEqual(h.messaging.attemptCount(.patch, messageID: "om_seg_1"), 2)
    }

    /// Lets the pane's next unforced pass through as if its backoff had run out.
    @MainActor
    private func expireBackoff(_ h: Harness) {
        h.coordinator.topicStore.paneStates[h.pane.id]?.sendFailure?.retryAt = .distantPast
    }

    @MainActor
    func testRecalledCardIsGivenUpAndItsTurnFinishesOnANewCard() async throws {
        defaults.set(AppLanguage.simplifiedChinese.rawValue, forKey: AppLanguage.defaultsKey)
        Localization.shared.set(.simplifiedChinese)
        defer { Localization.shared.set(.english) }
        let h = try await makeBoundHarness()
        defer { h.coordinator.stop(); h.model.closeAll() }
        h.setScreen(Self.workingScreen)
        h.setLines(["> 检查构建", "", "● Bash(swift build)"])
        let passError1 = await unforcedPass(h)
        XCTAssertNil(passError1)
        XCTAssertEqual(h.messaging.patchedCards.last?.messageID, "om_seg_1")

        // The owner recalls the card: Feishu rejects every later update of it.
        h.messaging.failSend(.patch, messageID: "om_seg_1", times: nil)
        var delays: [TimeInterval] = []
        for attempt in 1...FeishuBridgeSyncEngine.maxCardPatchRejections {
            h.setLines(["> 检查构建", "", "● Bash(swift build)", "  step \(attempt)"])
            let started = Date()
            let rejected = await unforcedPass(h)
            XCTAssertEqual(rejected as? FeishuBridgeError, MockFeishuMessaging.rejection, "Attempt \(attempt) fails")
            XCTAssertEqual(h.messaging.attemptCount(.patch, messageID: "om_seg_1"), 1 + attempt)
            if let retryAt = h.coordinator.topicStore.paneStates[h.pane.id]?.sendFailure?.retryAt {
                delays.append(retryAt.timeIntervalSince(started))
            }
            expireBackoff(h)
        }
        XCTAssertEqual(delays.count, FeishuBridgeSyncEngine.maxCardPatchRejections - 1, "The last rejection gives the card up instead of scheduling a retry")
        XCTAssertEqual(delays, delays.sorted(), "Each wait is at least as long as the one before")
        XCTAssertGreaterThanOrEqual(delays[0], FeishuBridgeSyncEngine.sendRetryBaseDelay - 0.5)
        XCTAssertNil(h.coordinator.topicStore.paneStates[h.pane.id]?.sendFailure)
        XCTAssertEqual(h.coordinator.topicStore.paneStates[h.pane.id]?.streamBuffer?.segmentCardIDs, [])

        // The stream goes on in a new card that carries the whole turn so far.
        let passError2 = await unforcedPass(h)
        XCTAssertNil(passError2)
        XCTAssertEqual(h.messaging.repliedCards.map(\.id), ["om_seg_1", "om_seg_2"])
        XCTAssertTrue(Self.text(h.messaging.repliedCards[1].data).contains("检查构建"))
        XCTAssertEqual(h.coordinator.boundTopics[h.pane.id]?.streamingMessageID, "om_seg_2")
        let attemptsOnRecalledCard = h.messaging.attemptCount(.patch, messageID: "om_seg_1")

        // The turn finishes: the completion mention reaches the owner on the new card.
        h.setScreen(Self.idleScreen)
        h.setLines(["> 检查构建", "", "● Bash(swift build)", "", "  构建已通过。"])
        _ = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)
        let finished = try XCTUnwrap(h.messaging.patchedCards.last { $0.messageID == "om_seg_2" })
        XCTAssertTrue(Self.text(finished.data).contains("构建已通过。"))
        XCTAssertTrue(Self.text(finished.data).contains("<at id=ou_owner_failure></at>"), "The owner is told the turn finished")
        XCTAssertEqual(h.messaging.attemptCount(.patch, messageID: "om_seg_1"), attemptsOnRecalledCard, "The recalled card is left alone")
    }

    @MainActor
    func testRateLimitedPatchWaitsLongerEachTimeAndKeepsItsCard() async throws {
        let h = try await makeBoundHarness()
        defer { h.coordinator.stop(); h.model.closeAll() }
        h.setScreen(Self.workingScreen)
        let limited = FeishuBridgeSyncEngine.maxCardPatchRejections + 3
        h.messaging.failSend(.patch, messageID: "om_seg_1", times: limited, with: MockFeishuMessaging.rateLimit)

        var delays: [TimeInterval] = []
        for attempt in 1...limited {
            h.setLines(["> 检查构建", "", "● Bash(swift build)", "  step \(attempt)"])
            let started = Date()
            let error = await unforcedPass(h)
            XCTAssertEqual(error as? FeishuBridgeError, MockFeishuMessaging.rateLimit)
            let failure = try XCTUnwrap(h.coordinator.topicStore.paneStates[h.pane.id]?.sendFailure, "A rate limit never gives the card up")
            XCTAssertEqual(failure.rejections, 0)
            delays.append(failure.retryAt.timeIntervalSince(started))
            await unforcedPass(h)
            XCTAssertEqual(h.messaging.attemptCount(.patch, messageID: "om_seg_1"), attempt, "No attempt before the wait is over")
            expireBackoff(h)
        }
        XCTAssertGreaterThan(delays[limited - 1], delays[0] * 4, "The wait grows with each failure")
        XCTAssertLessThanOrEqual(delays.max() ?? 0, FeishuBridgeSyncEngine.sendRetryMaxDelay + 0.5)

        // Feishu accepts requests again: the same card is updated and the failure is forgotten.
        h.setLines(["> 检查构建", "", "● Bash(swift build)", "  done waiting"])
        let passError3 = await unforcedPass(h)
        XCTAssertNil(passError3)
        XCTAssertEqual(h.messaging.patchedCards.last?.messageID, "om_seg_1")
        XCTAssertTrue(Self.text(try XCTUnwrap(h.messaging.patchedCards.last?.data)).contains("done waiting"))
        XCTAssertEqual(h.messaging.repliedCards.map(\.id), ["om_seg_1"], "No new card was needed")
        XCTAssertNil(h.coordinator.topicStore.paneStates[h.pane.id]?.sendFailure)
    }

    @MainActor
    func testSendFailuresAreSortedByWhetherRetryingCanHelp() {
        typealias Engine = FeishuBridgeSyncEngine
        XCTAssertEqual(Engine.classifySendFailure(FeishuBridgeError.apiError(99991400, "request trigger frequency limit")), .retryLater)
        XCTAssertEqual(Engine.classifySendFailure(FeishuBridgeError.apiError(230020, "This operation triggers the frequency limit")), .retryLater)
        XCTAssertEqual(Engine.classifySendFailure(FeishuBridgeError.apiError(-1, "<html>502 Bad Gateway</html>")), .retryLater)
        XCTAssertEqual(Engine.classifySendFailure(URLError(.timedOut)), .retryLater)
        XCTAssertEqual(Engine.classifySendFailure(FeishuBridgeError.notConfigured), .retryLater)
        XCTAssertEqual(Engine.classifySendFailure(FeishuBridgeError.apiError(230011, "The message has been recalled.")), .rejected)
        XCTAssertEqual(Engine.classifySendFailure(FeishuBridgeError.apiError(230028, "content audit")), .rejected)

        XCTAssertEqual(Engine.sendRetryDelay(afterFailures: 1), 2)
        XCTAssertEqual(Engine.sendRetryDelay(afterFailures: 2), 4)
        XCTAssertEqual(Engine.sendRetryDelay(afterFailures: 3), 8)
        XCTAssertEqual(Engine.sendRetryDelay(afterFailures: 30), Engine.sendRetryMaxDelay)
        XCTAssertEqual(Engine.sendRetryDelay(afterFailures: 100_000), Engine.sendRetryMaxDelay)
    }

    @MainActor
    func testFailedSecondNewCardDoesNotRepostTheFirst() async throws {
        let h = try await makeBoundHarness()
        defer { h.coordinator.stop(); h.model.closeAll() }
        h.setLines(["> 第一个问题", "", "  第一个回答完成。"])
        _ = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)
        XCTAssertEqual(h.messaging.repliedCards.map(\.id), ["om_seg_1"])

        // Two more turns arrive in one pass: each needs a new card, and the second one fails.
        h.setLines([
            "> 第一个问题", "", "  第一个回答完成。",
            "", "> 第二个问题", "", "  第二个回答完成。",
            "", "> 第三个问题", "", "  第三个回答完成。"
        ])
        h.messaging.failSend(.reply, call: 2, with: MockFeishuMessaging.rateLimit)
        do {
            _ = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)
            XCTFail("The pass should report the failed card")
        } catch {
            XCTAssertEqual(error as? FeishuBridgeError, MockFeishuMessaging.rateLimit)
        }
        XCTAssertEqual(h.messaging.repliedCards.map(\.id), ["om_seg_1", "om_seg_2"])
        XCTAssertEqual(h.coordinator.boundTopics[h.pane.id]?.streamingMessageID, "om_seg_2", "The card that went out is kept")

        _ = try await h.coordinator.syncPaneInternal(pane: h.pane, in: h.model, force: true, allowCreateTopic: false)
        XCTAssertEqual(h.messaging.repliedCards.map(\.id), ["om_seg_1", "om_seg_2", "om_seg_3"])
        let secondTurnCards = h.messaging.repliedCards.filter { Self.text($0.data).contains("第二个回答完成。") }
        XCTAssertEqual(secondTurnCards.map(\.id), ["om_seg_2"], "The second turn's card must not be posted twice")
        XCTAssertTrue(Self.text(h.messaging.repliedCards[2].data).contains("第三个回答完成。"))
    }
}
