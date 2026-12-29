import CryptoKit
import Darwin
import FugueCodingAgents
import FugueFoundation
import os
import XCTest
import CTerminal
@testable import Fugue
import struct FugueServerSettingsKit.RelayAddress
import FugueTestDefaults

extension FeishuBridgeTests {
    @MainActor
    func testLocalTerminalTurnsRapidFollowUpsAndAgySpinnerAttachMentionFooter() async throws {
        defaults.set(AppLanguage.simplifiedChinese.rawValue, forKey: AppLanguage.defaultsKey)
        Localization.shared.set(.simplifiedChinese)

        // 1. Live agy 8-dot Braille spinner sitting 8 lines above the bottom chrome must be detected as working.
        let agyWorkingScreen = [
            "● Bash(swift test) (ctrl+o to expand)",
            "⢿  Running swift test in worktree...",
            "└ Tip: Use /skills to browse and manage agent skills.",
            "────────────────────────────────────────────────────────────",
            ">",
            "────────────────────────────────────────────────────────────",
            "  ● [00:23:45] 1m 30s timer running",
            "esc to cancel                                   auto · Claude Opus 5.5 · high"
        ].joined(separator: "\n")
        let agyViewport = try XCTUnwrap(FeishuViewportExtractor.extract(from: agyWorkingScreen, maxLines: 20))
        XCTAssertTrue(agyViewport.isLikelyWorking, "Live agy 8-dot Braille spinner above composer/docked rows must keep state .working")

        // 2. Local terminal turns in an auto-bound pane must stay silent on banner / prompt-only / working,
        //    and attach `发送给：@owner` upon completion for every turn (including rapid back-to-back turns).
        let mockMessaging = MockFeishuMessaging()
        mockMessaging.identityToReturn = FeishuBotIdentity(botName: "Fugue", botOpenID: "ou_bot_local")
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let pane = try XCTUnwrap(model.newTab(
            cwd: "/tmp",
            command: .testAgent("agy"),
            label: "Antigravity"
        ))
        pane.title = "Antigravity"
        try await waitForProcess(in: pane)

        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: mockMessaging, modelsProvider: { [model] })
        defer { coordinator.stop() }
        var currentScreen = """
              ▄▀▀▄        Antigravity CLI 1.5.10
             ▀▀▀▀▀▀       Orchestrator (Carbon)
        """
        var trackALines: [String]? = nil
        coordinator.terminalCaptureProvider = { _ in currentScreen }
        coordinator.trackAStreamLinesProvider = { _ in trackALines }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_local_mention",
            appSecret: "sec_local_mention",
            targetID: "ou_owner_local",
            receiveIDType: .openID,
            allowInboundControl: true,
            ownerOpenID: "ou_owner_local"
        ))

        // Initial idle startup banner must NOT prematurely @-ping.
        let rawBound = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        let bound = try XCTUnwrap(rawBound)
        let initCardStr = String(decoding: try XCTUnwrap(mockMessaging.repliedCards.last?.data), as: UTF8.self)
        XCTAssertFalse(initCardStr.contains("<at id="), "Initial startup banner must not carry @mention")

        // Local Turn 1 starts: prompt-only frame (before reply) must stay .working without premature @mention.
        mockMessaging.patchedCards.removeAll()
        trackALines = ["> 检查构建"]
        let rawPromptOnly = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: false)
        let promptOnly = try XCTUnwrap(rawPromptOnly)
        XCTAssertEqual(promptOnly.activityState, .working, "Prompt-only local turn must wait for reply before mentioning")
        let promptOnlyPatch = String(decoding: try XCTUnwrap(mockMessaging.patchedCards.last?.data), as: UTF8.self)
        XCTAssertFalse(promptOnlyPatch.contains("<at id="), "Prompt-only local turn must not prematurely @-ping")

        // Local Turn 1 still working with agy 8-dot Braille spinner on screen -> stays silent.
        mockMessaging.patchedCards.removeAll()
        currentScreen = agyWorkingScreen
        trackALines = ["> 检查构建", "", "● Bash(swift build)"]
        let rawWorking = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: false)
        XCTAssertEqual(try XCTUnwrap(rawWorking).activityState, .working)
        let workingPatch = String(decoding: try XCTUnwrap(mockMessaging.patchedCards.last?.data), as: UTF8.self)
        XCTAssertFalse(workingPatch.contains("<at id="), "Working local turn must not @-ping mid-turn")

        // Local Turn 1 finishes (spinner gone, reply rendered) -> attaches 发送给：@owner on Card #1.
        mockMessaging.patchedCards.removeAll()
        currentScreen = "Antigravity CLI 1.5.10\n"
        trackALines = ["> 检查构建", "", "● Bash(swift build)", "", "  构建已通过。"]
        let rawTurn1Done = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: false)
        XCTAssertEqual(try XCTUnwrap(rawTurn1Done).activityState, .idle)
        let turn1CardID = try XCTUnwrap(mockMessaging.repliedCards.last?.id)
        let turn1DoneStr = String(decoding: try XCTUnwrap(mockMessaging.patchedCards.last(where: { $0.messageID == turn1CardID })?.data), as: UTF8.self)
        XCTAssertTrue(turn1DoneStr.contains("构建已通过。"))
        XCTAssertTrue(turn1DoneStr.contains("发送给：<at id=ou_owner_local></at>"), "Completed local Turn 1 must @ owner")

        // Local Turn 2 + Turn 3 arrive back-to-back in one tick -> Turn 2 seals WITH @owner and Turn 3 completes WITH @owner.
        mockMessaging.repliedCards.removeAll()
        mockMessaging.patchedCards.removeAll()
        trackALines = [
            "> 检查构建", "", "● Bash(swift build)", "", "  构建已通过。",
            "", "> 第二个本地问题", "", "  第二个回答完成。",
            "", "> 第三个本地问题", "", "  第三个回答完成。"
        ]
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: false)
        XCTAssertEqual(mockMessaging.repliedCards.count, 2, "Turn 2 and Turn 3 should each get a segment card")
        let turn2CardStr = String(decoding: mockMessaging.repliedCards[0].data, as: UTF8.self)
        let turn3CardStr = String(decoding: mockMessaging.repliedCards[1].data, as: UTF8.self)
        XCTAssertTrue(turn2CardStr.contains("第二个回答完成。"))
        XCTAssertTrue(turn2CardStr.contains("发送给：<at id=ou_owner_local></at>"), "Sealed completed prior turn must keep @owner")
        XCTAssertTrue(turn3CardStr.contains("第三个回答完成。"))
        XCTAssertTrue(turn3CardStr.contains("发送给：<at id=ou_owner_local></at>"), "Final local turn must @ owner")

        // 3. Early follow-up Feishu prompt sealing an unsettled Collaborator card must preserve Collaborator's @mention,
        //    and a subsequent local terminal turn must re-target Owner (not the previous collaborator).
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_grant_alice_local",
            messageID: "om_grant_alice_local",
            rootID: bound.rootMessageID,
            parentID: bound.rootMessageID,
            chatID: "p2p_local",
            chatType: "p2p",
            senderOpenID: "ou_owner_local",
            text: "/grant @_user_1 5 1h",
            mentions: [FeishuMessageMention(key: "@_user_1", openID: "ou_alice_early", name: "Alice")]
        )))

        mockMessaging.repliedCards.removeAll()
        mockMessaging.patchedCards.removeAll()
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_alice_early_1",
            messageID: "om_alice_early_1",
            rootID: bound.rootMessageID,
            parentID: bound.rootMessageID,
            chatID: "p2p_local",
            chatType: "p2p",
            senderOpenID: "ou_alice_early",
            text: "帮我查一下接口"
        )))
        let aliceCardID = try XCTUnwrap(mockMessaging.repliedCards.last?.id)

        // Agent replies to Alice, still inside settle window (not yet mentioned).
        trackALines?.append(contentsOf: ["", "> 帮我查一下接口", "", "  接口返回 200 正常。"])
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: false)
        let aliceMidStr = String(decoding: try XCTUnwrap(mockMessaging.patchedCards.last(where: { $0.messageID == aliceCardID })?.data), as: UTF8.self)
        XCTAssertFalse(aliceMidStr.contains("<at id="), "Alice's card should still be settling before follow-up arrives")

        // Owner sends a follow-up prompt in Feishu BEFORE Alice's settle window expires -> sealing Alice's card must attach @Alice!
        mockMessaging.patchedCards.removeAll()
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_owner_followup_early",
            messageID: "om_owner_followup_early",
            rootID: bound.rootMessageID,
            parentID: bound.rootMessageID,
            chatID: "p2p_local",
            chatType: "p2p",
            senderOpenID: "ou_owner_local",
            text: "收到，顺便检查超时配置"
        )))
        let sealedAliceStr = String(decoding: try XCTUnwrap(mockMessaging.patchedCards.last(where: { $0.messageID == aliceCardID })?.data), as: UTF8.self)
        XCTAssertTrue(sealedAliceStr.contains("发送给：<at id=ou_alice_early></at>"), "Sealing an unsettled card on follow-up prompt must not drop requester's @mention")

        // 4. App restart must preserve existing tail card's `lastMentionOpenID` when patched again.
        var restoredBinding = try XCTUnwrap(coordinator.boundTopics[pane.id])
        restoredBinding.lastMentionOpenID = "ou_owner_local"
        restoredBinding.pendingCompletionNotifyOpenID = nil
        restoredBinding.pendingTurnPrompt = nil
        restoredBinding.pendingTurnSentAt = nil
        restoredBinding.activityState = .working
        defaults.set(try JSONEncoder().encode([pane.id: restoredBinding]), forKey: "feishuBridgeTopicBindings")
        let restarted = FeishuBridgeCoordinator(defaults: defaults, messaging: mockMessaging, modelsProvider: { [model] })
        defer { restarted.stop() }
        restarted.terminalCaptureProvider = { _ in currentScreen }
        restarted.trackAStreamLinesProvider = { _ in trackALines }
        mockMessaging.patchedCards.removeAll()
        _ = try await restarted.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: false)
        let restartedPatch = String(decoding: try XCTUnwrap(mockMessaging.patchedCards.last(where: { $0.messageID == restoredBinding.streamingMessageID })?.data), as: UTF8.self)
        XCTAssertTrue(restartedPatch.contains("发送给：<at id=ou_owner_local></at>"), "Patching a restored tail card must preserve lastMentionOpenID")
    }

    // MARK: - P0 Security, Protocol, Perf & Modular Regression Tests

    @MainActor
    func testFailClosedOwnerAuthRejectsUnpairedGroupAndEmptySendersWhilePreservingP2P() async throws {
        let mockMessaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let pane = try XCTUnwrap(model.newTab(
            cwd: "/tmp",
            command: .testAgent(),
            label: "Claude Code"
        ))
        pane.title = "Claude Code"
        try await waitForProcess(in: pane)

        var deliveredPrompts: [String] = []
        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [model] }
        )
        defer { coordinator.stop() }
        coordinator.terminalCaptureProvider = { _ in "⏺ Ready." }
        coordinator.textDeliveryObserver = { _, text, _ in deliveredPrompts.append(text) }

        // 1. Group chat with empty `ownerOpenID` MUST fail closed (never grant L2 Owner!).
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_sec",
            appSecret: "sec_sec",
            targetID: "oc_shared_group",
            receiveIDType: .chatID,
            domain: .feishu,
            allowInboundControl: true,
            ownerOpenID: ""
        ))
        let rawBound = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        let bound = try XCTUnwrap(rawBound)

        let groupMsgFromStranger = FeishuInboundMessage(
            eventID: "evt_unowned_group_1",
            messageID: "om_unowned_1",
            rootID: bound.rootMessageID,
            parentID: bound.streamingMessageID,
            chatID: "oc_shared_group",
            chatType: "group",
            senderOpenID: "ou_stranger",
            text: "rm -rf /"
        )
        XCTAssertFalse(coordinator.isOwnerMessage(groupMsgFromStranger), "Unowned group chat must fail closed")
        _ = await coordinator.handleInboundEvent(.message(groupMsgFromStranger))
        XCTAssertTrue(deliveredPrompts.isEmpty, "Unowned group message must never deliver to pane")

        let groupCardFromStranger = FeishuInboundCardAction(
            eventID: "evt_unowned_card_1",
            openMessageID: bound.rootMessageID,
            openChatID: "oc_shared_group",
            operatorOpenID: "ou_stranger",
            value: ["op": "launcher_submit"]
        )
        XCTAssertFalse(coordinator.isOwnerCardAction(groupCardFromStranger), "Unowned card action must fail closed")

        // 2. Even with `ownerOpenID` set, empty or whitespace senderOpenID / operatorOpenID MUST fail closed.
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_sec",
            appSecret: "sec_sec",
            targetID: "oc_shared_group",
            receiveIDType: .chatID,
            domain: .feishu,
            allowInboundControl: true,
            ownerOpenID: "ou_real_owner"
        ))
        let emptySenderMsg = FeishuInboundMessage(
            eventID: "evt_empty_sender",
            messageID: "om_empty_sender",
            rootID: bound.rootMessageID,
            parentID: bound.streamingMessageID,
            chatID: "oc_shared_group",
            chatType: "group",
            senderOpenID: "   ",
            text: "should be rejected"
        )
        XCTAssertFalse(coordinator.isOwnerMessage(emptySenderMsg))
        _ = await coordinator.handleInboundEvent(.message(emptySenderMsg))
        XCTAssertTrue(deliveredPrompts.isEmpty)

        let emptyOperatorCard = FeishuInboundCardAction(
            eventID: "evt_empty_op",
            openMessageID: bound.rootMessageID,
            openChatID: "oc_shared_group",
            operatorOpenID: "",
            value: ["op": "launcher_submit"]
        )
        XCTAssertFalse(coordinator.isOwnerCardAction(emptyOperatorCard))

        // 3. Auto-pair refuses empty senderOpenID and refuses non-owner when ownerOpenID is already set.
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_sec",
            appSecret: "sec_sec",
            targetID: "",
            receiveIDType: .chatID,
            domain: .feishu,
            allowInboundControl: true,
            ownerOpenID: "ou_real_owner"
        ))
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_hijack_pair",
            messageID: "om_hijack",
            rootID: nil,
            parentID: nil,
            chatID: "oc_evil_group",
            chatType: "group",
            senderOpenID: "ou_attacker",
            text: "hello"
        )))
        XCTAssertEqual(coordinator.preferences.trimmedTargetID, "", "Non-owner must not hijack unpaired targetID")

        // 4. Single-user p2p DM with empty ownerOpenID still preserves auto-bind convenience.
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_sec",
            appSecret: "sec_sec",
            targetID: "ou_dm_user",
            receiveIDType: .openID,
            domain: .feishu,
            allowInboundControl: true,
            ownerOpenID: ""
        ))
        let dmMsg = FeishuInboundMessage(
            eventID: "evt_dm_valid",
            messageID: "om_dm_1",
            rootID: nil,
            parentID: nil,
            chatID: "oc_p2p_1",
            chatType: "p2p",
            senderOpenID: "ou_dm_user",
            text: "hello"
        )
        XCTAssertTrue(coordinator.isOwnerMessage(dmMsg), "Single-user p2p DM should still allow auto-bind")
    }

    func testProto3ZeroDefaultPongFrameDecodingFragmentBoundsAndCardActionSLA() async throws {
        // 1. Proto3 omits all default-0 varints (`sequenceID=0`, `logID=0`, `service=0`, `method=0`);
        //    only field 5 (header `type=pong`) and field 8 (payload JSON) are present on the wire.
        var headerData = Data()
        ProtobufWireEncoder.appendStringField(1, value: "type", to: &headerData)
        ProtobufWireEncoder.appendStringField(2, value: "pong", to: &headerData)
        var frameData = Data()
        ProtobufWireEncoder.appendBytesField(5, value: headerData, to: &frameData)
        ProtobufWireEncoder.appendBytesField(8, value: Data(#"{"PingInterval":60}"#.utf8), to: &frameData)

        let decoded = try FeishuFrameCodec.decode(frameData)
        XCTAssertEqual(decoded.sequenceID, 0)
        XCTAssertEqual(decoded.logID, 0)
        XCTAssertEqual(decoded.service, 0)
        XCTAssertEqual(decoded.method, 0)
        XCTAssertEqual(decoded.header("type"), "pong")
        XCTAssertEqual(decoded.payload, Data(#"{"PingInterval":60}"#.utf8))

        // 2. Bounded FeishuFragmentAssembler enforces maxBuckets, maxBufferedBytes, and maxPartsPerMessage.
        let assembler = FeishuFragmentAssembler(
            maxBufferedBytes: 16,
            maxBuckets: 2,
            maxPartsPerMessage: 3,
            bucketTTL: 60
        )
        let t0 = Date(timeIntervalSince1970: 1_000)
        // Rejects excessive part count (`sum > maxPartsPerMessage`).
        XCTAssertNil(assembler.ingest(messageID: "too_many", sum: 4, seq: 0, payload: Data("ab".utf8), now: t0))
        XCTAssertEqual(assembler.activeBucketCount, 0)

        // Evicts oldest bucket when exceeding `maxBuckets == 2`.
        XCTAssertNil(assembler.ingest(messageID: "m1", sum: 2, seq: 0, payload: Data("1234".utf8), now: t0))
        XCTAssertNil(assembler.ingest(messageID: "m2", sum: 2, seq: 0, payload: Data("5678".utf8), now: t0.addingTimeInterval(1)))
        XCTAssertNil(assembler.ingest(messageID: "m3", sum: 2, seq: 0, payload: Data("9012".utf8), now: t0.addingTimeInterval(2)))
        XCTAssertEqual(assembler.activeBucketCount, 2)
        // `m1` was evicted, so part 1 alone cannot complete `m1`.
        XCTAssertNil(assembler.ingest(messageID: "m1", sum: 2, seq: 1, payload: Data("xxxx".utf8), now: t0.addingTimeInterval(3)))
        XCTAssertLessThanOrEqual(assembler.totalBufferedBytes, 16)

        // Evicts oldest bucket when exceeding `maxBufferedBytes == 16`.
        let byteAssembler = FeishuFragmentAssembler(maxBufferedBytes: 10, maxBuckets: 8, maxPartsPerMessage: 4)
        XCTAssertNil(byteAssembler.ingest(messageID: "b1", sum: 2, seq: 0, payload: Data(repeating: 0x41, count: 6), now: t0))
        XCTAssertNil(byteAssembler.ingest(messageID: "b2", sum: 2, seq: 0, payload: Data(repeating: 0x42, count: 6), now: t0.addingTimeInterval(1)))
        XCTAssertLessThanOrEqual(byteAssembler.totalBufferedBytes, 10)
        XCTAssertEqual(byteAssembler.activeBucketCount, 1)

        // 3. Card action SLA helper returns promptly on fast handler AND beats slow handler without blocking.
        let sampleEvent = FeishuInboundEvent.cardAction(FeishuInboundCardAction(
            eventID: "evt_sla",
            openMessageID: "om_sla",
            openChatID: "oc_sla",
            operatorOpenID: "ou_sla",
            value: ["op": "noop"]
        ))
        let fastResult = await FeishuLongConnectionClient.invokeCardActionWithinSLA(
            event: sampleEvent,
            handler: { _ in ["toast": ["type": "info"]] },
            budgetSeconds: 0.5
        )
        XCTAssertEqual((fastResult?["toast"] as? [String: String])?["type"], "info")

        let slowStart = Date()
        let slowResult = await FeishuLongConnectionClient.invokeCardActionWithinSLA(
            event: sampleEvent,
            handler: { _ in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                return ["toast": ["type": "late"]]
            },
            budgetSeconds: 0.08
        )
        let elapsed = Date().timeIntervalSince(slowStart)
        XCTAssertNil(slowResult, "Slow card action must fall back to empty ACK within SLA budget")
        XCTAssertLessThan(elapsed, 0.5, "SLA timeout must not block waiting for slow handler completion")
    }

    @MainActor
    func testInjectedLongConnectionTransportDecouplesCoordinator() async throws {
        final class MockTransport: FeishuLongConnectionTransport, @unchecked Sendable {
            var onStateChange: (@Sendable (FeishuConnectionState) -> Void)?
            var onInboundEvent: (@Sendable (FeishuInboundEvent) async -> [String: Any]?)?
            var startedCount = 0
            var stoppedCount = 0

            func start(preferences: FeishuBridgePreferences) {
                startedCount += 1
                onStateChange?(.connected)
            }

            func stop() {
                stoppedCount += 1
            }
        }

        let transport = MockTransport()
        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: MockFeishuMessaging(),
            transport: transport,
            modelsProvider: { [] }
        )
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_mock_ws",
            appSecret: "sec_mock_ws",
            targetID: "ou_owner",
            receiveIDType: .openID,
            ownerOpenID: "ou_owner"
        ))
        coordinator.startIfEnabled()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertGreaterThanOrEqual(transport.startedCount, 1)
        XCTAssertEqual(coordinator.connectionState, .connected)
        coordinator.stop()
        XCTAssertGreaterThanOrEqual(transport.stoppedCount, 1)
    }

    func testFeishuExitCacheStoreAsyncLifecycleGenerationGuardAndCapping() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("feishu-exit-cache-store-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = FeishuExitCacheStore(directory: dir, usesTempIsolation: true, flushInterval: 10.0)
        let paneID = UUID()

        // 1. Write-through memory snapshot is immediately readable even before flush.
        store.record("line 1\nline 2", for: paneID)
        let memRead = await store.read(for: paneID)
        XCTAssertEqual(memRead, "line 1\nline 2")

        // 2. Explicit async flush persists to disk and fresh store instance reads it back.
        await store.flush()
        let fileURL = store.fileURL(for: paneID)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        let freshStore = FeishuExitCacheStore(directory: dir, usesTempIsolation: true)
        let diskRead = await freshStore.read(for: paneID)
        XCTAssertEqual(diskRead, "line 1\nline 2")

        // 3. takeAndDelete returns cached text, removes file, and prevents stale flush resurrection.
        let taken = await store.takeAndDelete(for: paneID, needRead: true)
        XCTAssertEqual(taken, "line 1\nline 2")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        await store.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        let afterDelete = await store.read(for: paneID)
        XCTAssertNil(afterDelete)

        // 4. UTF-8 capping respects multi-byte character boundaries cleanly.
        let multiByte = String(repeating: "中", count: 10) // 30 UTF-8 bytes
        let capped = FeishuExitCacheStore.cappedText(multiByte, maxBytes: 10)
        XCTAssertEqual(capped, "中中中")
        XCTAssertLessThanOrEqual(capped.utf8.count, 10)

        // 5. clearAll removes directory entries.
        store.record("temp", for: paneID)
        await store.flush()
        await store.clearAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    @MainActor
    func testUnifiedCoordinatorMetadataSlashCommandsEndpointsDeployAndStreamBuffer() async throws {
        // 1. Resume detection & displayName drift fixes.
        XCTAssertTrue(FeishuBridgeCoordinator.looksLikeResumedSessionOnBind(
            cleanLines: ["~ $ agy --conversation conv-99"]
        ))
        XCTAssertTrue(FeishuBridgeCoordinator.looksLikeResumedSessionOnBind(
            cleanLines: ["~ $ cursor-agent --resume abc-123"]
        ))
        let displayModel = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { displayModel.closeAll() }
        let cursorPane = try XCTUnwrap(displayModel.newTab(
            cwd: "/tmp",
            command: .testAgent("cursor-agent")
        ))
        cursorPane.title = "cursor-agent"
        try await waitForProcess(in: cursorPane)
        XCTAssertEqual(FeishuBridgeCoordinator.resolveAgentDisplayName(for: cursorPane), "Cursor")
        cursorPane.title = "cursor"
        XCTAssertEqual(FeishuBridgeCoordinator.resolveAgentDisplayName(for: cursorPane), "Cursor")

        // 2. Unified FeishuSlashCommand parser & FeishuEndpoint URL builder (including `/` escaping).
        XCTAssertEqual(FeishuSlashCommand.parse("/web"), .web)
        XCTAssertEqual(FeishuSlashCommand.parse("/terminal"), .web)
        XCTAssertEqual(FeishuSlashCommand.parse("/relay check tests"), .relay(instruction: "check tests"))
        XCTAssertEqual(FeishuSlashCommand.parse("/share topic"), .share(query: "topic"))
        XCTAssertEqual(FeishuSlashCommand.parse("/grant list"), .grants)
        XCTAssertEqual(FeishuSlashCommand.parse("/grants"), .grants)
        XCTAssertEqual(FeishuSlashCommand.parse("/grant @_user_1 5 1h"), .grant(args: ["@_user_1", "5", "1h"]))
        XCTAssertEqual(FeishuSlashCommand.parse("/revoke @_user_1"), .ungrant(args: ["@_user_1"]))

        let msgURL = try FeishuEndpoint.message(domain: .feishu, messageID: "om_123/../evil")
        XCTAssertFalse(msgURL.absoluteString.contains("/../"), "Path segment must percent-encode slashes")
        XCTAssertTrue(msgURL.absoluteString.contains("om_123%2F..%2Fevil"))

        // 3. Personal repo URL removed from Settings relay deploy command.
        let defaultDeploy = RelayAddress.deployCommand(port: 9000, repoURL: nil)
        XCTAssertFalse(defaultDeploy.contains("devbox.qa"), "Personal repo URL must never appear in UI copy")
        XCTAssertTrue(defaultDeploy.contains("--port 9000"))
        let customDeploy = RelayAddress.deployCommand(port: 9000, repoURL: "git@example.com:org/fugue.git")
        XCTAssertTrue(customDeploy.contains("git@example.com:org/fugue.git"))

        // 4. Bounded incremental UTF-8 StreamOutputBuffer handles split multi-byte characters and maxBytes cap.
        let streamBuffer = FeishuAgentCLIRunner.StreamOutputBuffer(maxBytes: 10)
        let chineseBytes = Array("你好世界".utf8) // 12 bytes total (3 bytes per char)
        XCTAssertFalse(streamBuffer.append(Data(chineseBytes[0..<4]), stopWhenOutputMatches: nil)) // '你' + 1st byte of '好'
        XCTAssertFalse(streamBuffer.append(Data(chineseBytes[4..<6]), stopWhenOutputMatches: nil)) // remaining 2 bytes of '好'
        XCTAssertEqual(streamBuffer.snapshotString(), "你好")
        XCTAssertFalse(streamBuffer.isTruncated)
        XCTAssertFalse(streamBuffer.append(Data(chineseBytes[6..<12]), stopWhenOutputMatches: nil)) // capped to 4 more bytes (total 10)
        XCTAssertTrue(streamBuffer.isTruncated)
        XCTAssertEqual(streamBuffer.byteCount, 10)

        // 5. Unchanged streaming ticks do not bump `lastUpdatedAt` (stops UserDefaults write storm).
        let mockMessaging = MockFeishuMessaging()
        let canonicalTmp = URL(fileURLWithPath: "/tmp").resolvingSymlinksInPath().path
        let model = WorkspaceModel(cwd: canonicalTmp, defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let pane = try XCTUnwrap(model.newTab(
            cwd: canonicalTmp,
            command: .testAgent(),
            label: "Claude Code"
        ))
        pane.title = "Claude Code"
        try await waitForProcess(in: pane)
        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [model] }
        )
        defer { coordinator.stop() }
        coordinator.idleCompletionSettleInterval = 0
        coordinator.terminalCaptureProvider = { _ in "⏺ Steady state output." }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_steady",
            appSecret: "sec_steady",
            targetID: "ou_steady",
            receiveIDType: .openID,
            ownerOpenID: "ou_steady"
        ))
        // Tick 1 creates topic; Tick 2 stabilizes foreground/completion tracking; wait briefly for child proc stats to settle;
        // Tick 3 establishes steady state; subsequent unchanged unforced & forced ticks must NOT bump lastUpdatedAt.
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        try? await Task.sleep(nanoseconds: 50_000_000)
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: false)
        let rawSteady = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: false)
        let steady = try XCTUnwrap(rawSteady)
        XCTAssertEqual(steady.activityState, .idle)
        XCTAssertNil(steady.pendingCompletionNotifyOpenID)
        let steadyUpdatedAt = steady.lastUpdatedAt
        try? await Task.sleep(nanoseconds: 25_000_000)
        let rawUnforced = try await coordinator.syncPaneInternal(pane: pane, in: model, force: false, allowCreateTopic: false)
        XCTAssertEqual(try XCTUnwrap(rawUnforced).lastUpdatedAt, steadyUpdatedAt, "Unforced steady tick must not bump lastUpdatedAt")
        let rawForced = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: false)
        XCTAssertEqual(try XCTUnwrap(rawForced).lastUpdatedAt, steadyUpdatedAt, "Forced unchanged steady tick must not bump lastUpdatedAt or rewrite UserDefaults")
    }

    // MARK: - Review Hardening Regression Tests

    func testDLPRedactionRegexesRunInLinearTimeOnPathologicalInputs() {
        // Pathological dot-heavy non-email string that previously triggered cubic ReDoS.
        let pathologicalEmail = String(repeating: "a", count: 10_000) + "@" + String(repeating: "a.", count: 5_000) + "!"
        let emailStart = Date()
        _ = FeishuStreamingCardBuilder.redactSensitiveAuditPatterns(pathologicalEmail, aggressive: true)
        XCTAssertLessThan(Date().timeIntervalSince(emailStart), 0.5, "Email audit regex must not suffer ReDoS")
    }

    func testProtobufWireScannerRejectsOverflowMalformedTagsAndZeroFieldNumbers() throws {
        // 1. 10-byte varint with bits above bit 63 set (`byte == 0x02` at shift 63) must throw varintOverflow.
        let overflow10Byte = Data([0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x02])
        var s1 = ProtobufWireScanner(overflow10Byte)
        XCTAssertThrowsError(try s1.readVarint()) { error in
            XCTAssertEqual(error as? ProtobufWireError, .varintOverflow)
        }

        // 2. 11-byte varint (continuation bit set on byte 10) must throw varintOverflow.
        let overflow11Byte = Data([0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x01])
        var s2 = ProtobufWireScanner(overflow11Byte)
        XCTAssertThrowsError(try s2.readVarint()) { error in
            XCTAssertEqual(error as? ProtobufWireError, .varintOverflow)
        }

        // 3. Max valid 10-byte varint (`UInt64.max`) decodes accurately.
        let maxValid = Data([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01])
        var s3 = ProtobufWireScanner(maxValid)
        XCTAssertEqual(try s3.readVarint(), UInt64.max)

        // 4. Truncated varint throws truncatedVarint.
        var s4 = ProtobufWireScanner(Data([0x80]))
        XCTAssertThrowsError(try s4.readVarint()) { error in
            XCTAssertEqual(error as? ProtobufWireError, .truncatedVarint)
        }

        // 5. Length-delimited overflow (`length == UInt64.max > Int.max`) throws lengthOverflow.
        var lenOverflow = Data([0x12]) // field 2, wireType 2
        lenOverflow.append(maxValid)
        var s5 = ProtobufWireScanner(lenOverflow)
        XCTAssertThrowsError(try s5.nextField()) { error in
            XCTAssertEqual(error as? ProtobufWireError, .lengthOverflow)
        }

        // 6. Unsupported wire type (3) throws unsupportedWireType(3).
        var s6 = ProtobufWireScanner(Data([0x0B])) // field 1, wireType 3
        XCTAssertThrowsError(try s6.nextField()) { error in
            XCTAssertEqual(error as? ProtobufWireError, .unsupportedWireType(3))
        }

        // 7. Invalid field number 0 (`Data([0x00, 0x00])`) throws invalidTag and is rejected by FeishuFrameCodec.
        var s7 = ProtobufWireScanner(Data([0x00, 0x00]))
        XCTAssertThrowsError(try s7.nextField()) { error in
            XCTAssertEqual(error as? ProtobufWireError, .invalidTag(0))
        }
        XCTAssertThrowsError(try FeishuFrameCodec.decode(Data([0x00, 0x00])))

        // 8. Oversized tag (> UInt32.max) throws invalidTag.
        var bigTagData = Data()
        ProtobufWireEncoder.appendVarint(UInt64(UInt32.max) + 8, to: &bigTagData)
        bigTagData.append(0x01)
        var s8 = ProtobufWireScanner(bigTagData)
        XCTAssertThrowsError(try s8.nextField()) { error in
            if case .invalidTag = error as? ProtobufWireError {
                // expected
            } else {
                XCTFail("Expected invalidTag, got \(error)")
            }
        }
    }

    func testLongConnectionInitialPongTimeoutTriggersReconnect() async throws {
        // Start a local loopback TCP server that completes the WebSocket upgrade handshake
        // and intentionally never replies to the initial ping frame.
        let listenFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(listenFD, 0)
        var reuse: Int32 = 1
        setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bindRes, 0)
        XCTAssertEqual(Darwin.listen(listenFD, 4), 0)

        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(listenFD, $0, &boundLen)
            }
        }
        let wsPort = Int(UInt16(bigEndian: boundAddr.sin_port))

        let serverStopFlag = OSAllocatedUnfairLock(initialState: false)
        let acceptedFDs = OSAllocatedUnfairLock(initialState: [Int32]())
        let acceptThread = DispatchQueue(label: "test.silent.ws.server")
        acceptThread.async {
            while !serverStopFlag.withLock({ $0 }) {
                let clientFD = Darwin.accept(listenFD, nil, nil)
                if clientFD < 0 { break }
                acceptedFDs.withLock { $0.append(clientFD) }
                // Perform minimal RFC 6455 WebSocket upgrade and then stay silent (no pong!).
                var buf = [UInt8](repeating: 0, count: 4096)
                let n = Darwin.recv(clientFD, &buf, buf.count, 0)
                if n > 0, let req = String(bytes: buf[0..<n], encoding: .utf8) {
                    var wsKey = ""
                    for line in req.components(separatedBy: "\r\n") {
                        if line.lowercased().hasPrefix("sec-websocket-key:") {
                            wsKey = line.dropFirst("sec-websocket-key:".count).trimmingCharacters(in: .whitespaces)
                            break
                        }
                    }
                    if !wsKey.isEmpty {
                        let acceptInput = wsKey + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
                        let digest = Insecure.SHA1.hash(data: Data(acceptInput.utf8))
                        let acceptVal = Data(digest).base64EncodedString()
                        let resp = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(acceptVal)\r\n\r\n"
                        _ = resp.withCString { Darwin.send(clientFD, $0, strlen($0), 0) }
                    }
                }
            }
        }
        defer {
            serverStopFlag.withLock { $0 = true }
            Darwin.shutdown(listenFD, SHUT_RDWR)
            Darwin.close(listenFD)
            for fd in acceptedFDs.withLock({ $0 }) {
                Darwin.shutdown(fd, SHUT_RDWR)
                Darwin.close(fd)
            }
        }

        final class SilentWSBootstrapURLProtocol: URLProtocol {
            nonisolated(unsafe) static var wsURLString: String = ""

            override class func canInit(with request: URLRequest) -> Bool {
                request.url?.path == "/callback/ws/endpoint"
            }

            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

            override func startLoading() {
                let body = #"{"code":0,"data":{"URL":"\#(Self.wsURLString)","ClientConfig":{"PingInterval":90}}}"#
                let data = Data(body.utf8)
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            }

            override func stopLoading() {}
        }

        SilentWSBootstrapURLProtocol.wsURLString = "ws://127.0.0.1:\(wsPort)/ws?service_id=7"
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SilentWSBootstrapURLProtocol.self]
        let session = URLSession(configuration: config)

        let states = OSAllocatedUnfairLock(initialState: [FeishuConnectionState]())
        let client = FeishuLongConnectionClient(session: session, pongTimeoutOverride: 0.15)
        defer { client.stop() }
        client.onStateChange = { state in
            states.withLock { $0.append(state) }
        }
        client.start(preferences: FeishuBridgePreferences(
            enabled: true,
            appID: "cli_pong_test",
            appSecret: "sec_pong_test",
            targetID: "ou_pong_test"
        ))

        // Wait up to 2.5s for `.connected` followed by a pong-timeout transition to `.failed` / `.reconnecting`.
        let deadline = Date().addingTimeInterval(2.5)
        var sawConnectedThenDisconnect = false
        while Date() < deadline {
            let observed = states.withLock { $0 }
            if let connIdx = observed.firstIndex(where: { if case .connected = $0 { return true }; return false }) {
                let afterConnected = observed[(connIdx + 1)...]
                if afterConnected.contains(where: {
                    switch $0 {
                    case .failed, .reconnecting: return true
                    default: return false
                    }
                }) {
                    sawConnectedThenDisconnect = true
                    break
                }
            }
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
        XCTAssertTrue(
            sawConnectedThenDisconnect,
            "Initial pong timeout watchdog must trigger reconnect promptly on silent socket; observed states: \(states.withLock { $0 })"
        )
    }

    func testCLIRunnerRunAsyncHonorsTaskCancellationAndAvoidsCloseRace() async {
        // 1. Swift Task cancellation terminates long-running subprocess promptly without waiting for full timeout.
        let start = Date()
        let task = Task<String?, Never> {
            await FeishuAgentCLIRunner.runAsync(
                executable: "/bin/sleep",
                arguments: ["10"],
                timeout: 10.0
            )
        }
        try? await Task.sleep(nanoseconds: 60_000_000)
        task.cancel()
        let cancelledResult = await task.value
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertNil(cancelledResult)
        XCTAssertLessThan(elapsed, 1.0, "Cancelling runAsync Task must terminate subprocess promptly")

        // 2. Early-match termination and timeout paths drain safely via POSIX read(2) without blocking or throwing ObjC exceptions.
        let earlyStart = Date()
        let early = await FeishuAgentCLIRunner.runAsync(
            executable: "/bin/sh",
            arguments: ["-c", "echo READY_MARKER; sleep 5"],
            timeout: 5.0,
            stopWhenOutputMatches: { $0.contains("READY_MARKER") }
        )
        let earlyElapsed = Date().timeIntervalSince(earlyStart)
        XCTAssertTrue(early?.contains("READY_MARKER") == true)
        XCTAssertLessThan(earlyElapsed, 1.5, "stopWhenOutputMatches in runAsync must return promptly without waiting for sleep 5")

        let timedOut = await FeishuAgentCLIRunner.runAsync(
            executable: "/bin/sh",
            arguments: ["-c", "echo PARTIAL_OUT; sleep 5"],
            timeout: 0.12,
            acceptOutputOnTimeout: true
        )
        XCTAssertTrue(timedOut?.contains("PARTIAL_OUT") == true)
    }

    func testFeishuExitCacheStorePreloadRespectsGenerationAndClearEpoch() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("feishu-exit-preload-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let paneID = UUID()
        let writer = FeishuExitCacheStore(directory: dir, usesTempIsolation: true)
        writer.record("persisted tail", for: paneID)
        await writer.flush()

        let reader = FeishuExitCacheStore(directory: dir, usesTempIsolation: true)
        await reader.preload(paneIDs: [paneID])
        let preloaded = await reader.read(for: paneID)
        XCTAssertEqual(preloaded, "persisted tail")

        // After clearAll, clearEpoch advances and preload does not resurrect deleted files.
        await reader.clearAll()
        await reader.preload(paneIDs: [paneID])
        let afterClear = await reader.read(for: paneID)
        XCTAssertNil(afterClear)
    }

    func testCardBuilderRedactionFastPathAndUnicodeEscapeFallback() throws {
        // 1. Clean JSON without any secret marker bypasses JSONSerialization completely (exact formatting preserved).
        let cleanJSON = "  { \"z_key\": 1, \"a_key\": \"all clear, no secrets here\" }  "
        XCTAssertEqual(FeishuStreamingCardBuilder.redactSecretsInJSON(cleanJSON), cleanJSON)

        // 2. Non-secret mention of a marker ("bearer") leaves clean containers intact & valid JSON.
        let benignBearerJSON = #"{"outer":{"msg":"bearer of good news"},"count":2}"#
        let benignOut = FeishuStreamingCardBuilder.redactSecretsInJSON(benignBearerJSON)
        let benignParsed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(benignOut.utf8)) as? [String: Any])
        XCTAssertEqual((benignParsed["outer"] as? [String: Any])?["msg"] as? String, "bearer of good news")

        // 3. JSON unicode-escaped secret marker (`\u0073k-` == `sk-`) still triggers JSON leaf redaction!
        let escapedSecretJSON = #"{"secret":"\u0073k-proj-1234567890abcdef1234567890"}"#
        let escapedOut = FeishuStreamingCardBuilder.redactSecretsInJSON(escapedSecretJSON)
        let escapedParsed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(escapedOut.utf8)) as? [String: Any])
        XCTAssertEqual(escapedParsed["secret"] as? String, "[REDACTED_SECRET]")

        // 4. Launcher working-directory placeholder uses ~/repos/Fugue.
        let launcherCard = FeishuStreamingCardBuilder.makeSessionLauncherCard(
            sessionOptions: [FeishuLauncherOption(value: "new_session", label: "New Session")],
            selectedSessionValue: "new_session",
            isNewSession: true,
            selectedAgent: .claude,
            modelOptions: [FeishuLauncherOption(value: FeishuAgentModelCatalog.defaultModelSentinel, label: "Default")],
            selectedModelValue: FeishuAgentModelCatalog.defaultModelSentinel,
            customModel: "",
            effortOptions: [],
            selectedEffortValue: FeishuAgentModelCatalog.defaultEffortSentinel,
            supportsFastMode: false,
            fastMode: false,
            customDirectory: "~/repos/Fugue",
            customSessionName: "",
            initialPrompt: ""
        )
        let launcherJSON = String(decoding: try launcherCard.encodedData(), as: UTF8.self)
        XCTAssertTrue(launcherJSON.contains("~/repos/Fugue"))
    }

    @MainActor
    func testTickTimerSuspendsWhenIdleWithoutAutoBindAndBacksOffWithAutoBind() {
        final class NoOpTransport: FeishuLongConnectionTransport, @unchecked Sendable {
            var onStateChange: (@Sendable (FeishuConnectionState) -> Void)?
            var onInboundEvent: (@Sendable (FeishuInboundEvent) async -> [String: Any]?)?
            func start(preferences: FeishuBridgePreferences) {}
            func stop() {}
        }

        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: MockFeishuMessaging(),
            transport: NoOpTransport(),
            modelsProvider: { [] }
        )
        defer { coordinator.stop() }

        // Unpaired bot (`targetID` empty -> `!isConfigured`) suspends tickTimer even with autoBindAgentPanes == true.
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_timer",
            appSecret: "sec_timer",
            targetID: "",
            receiveIDType: .openID,
            autoBindAgentPanes: true,
            ownerOpenID: ""
        ))
        coordinator.startIfEnabled()
        XCTAssertNil(coordinator.tickTimer, "tickTimer must stay suspended while bot is unpaired (!isConfigured)")

        // With autoBindAgentPanes == false and 0 bound topics, tickTimer stays suspended (nil).
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_timer",
            appSecret: "sec_timer",
            targetID: "ou_timer",
            receiveIDType: .openID,
            autoBindAgentPanes: false,
            ownerOpenID: "ou_timer"
        ))
        coordinator.startIfEnabled()
        XCTAssertNil(coordinator.tickTimer, "tickTimer must stay suspended with 0 bound topics and autoBindAgentPanes disabled")

        // With autoBindAgentPanes == true, tickTimer starts at 3s and backs off when 0 candidates exist.
        coordinator.updatePreferences { $0.autoBindAgentPanes = true }
        XCTAssertNotNil(coordinator.tickTimer)
        XCTAssertEqual(coordinator.currentTickInterval, 3.0)

        coordinator.adjustTickTimerCadence(sawCandidateAgentPane: false)
        XCTAssertEqual(coordinator.currentTickInterval, 6.0)
        coordinator.adjustTickTimerCadence(sawCandidateAgentPane: false)
        XCTAssertEqual(coordinator.currentTickInterval, 15.0)
        coordinator.adjustTickTimerCadence(sawCandidateAgentPane: false)
        XCTAssertEqual(coordinator.currentTickInterval, 30.0)
        coordinator.adjustTickTimerCadence(sawCandidateAgentPane: false)
        XCTAssertEqual(coordinator.currentTickInterval, 30.0, "Backoff caps at 30s")

        // Detecting a candidate pane immediately snaps cadence back to 3s.
        coordinator.adjustTickTimerCadence(sawCandidateAgentPane: true)
        XCTAssertEqual(coordinator.currentTickInterval, 3.0)
    }

    func testInboundParserPrecompiledRegexHelpers() {
        let markup = "<text_tag color='blue'>Working</text_tag>\n<font color='grey'>Body</font>\nSent to: <at id='ou_1'>Alice</at>\nPing <at id='ou_2'>Bob</at>"
        let stripped = FeishuInboundParser.stripCardMarkup(markup)
        XCTAssertTrue(stripped.contains("[Working]"))
        XCTAssertTrue(stripped.contains("Body"))
        XCTAssertTrue(stripped.contains("Ping Bob"))
        XCTAssertFalse(stripped.contains("<font"))
        XCTAssertFalse(stripped.contains("Sent to:"))

        let uuid = UUID()
        let parsedUUID = FeishuInboundParser.extractEmbeddedFuguePaneID(from: "meta block:\(uuid.uuidString.lowercased()) end")
        XCTAssertEqual(parsedUUID, uuid)
        XCTAssertNil(FeishuInboundParser.extractEmbeddedFuguePaneID(from: "no block marker here"))

        XCTAssertEqual(FeishuInboundParser.stripMentionPlaceholders("@_user_1   @_user_22 fix tests"), "fix tests")
        XCTAssertEqual(FeishuInboundParser.stripMentionPlaceholders("plain prompt"), "plain prompt")
    }

    @MainActor
    func testFeishuTopicStorePersistenceReconciliationAndProbeCache() async throws {
        let exitDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("feishu-topic-store-test-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: exitDir) }

        let store = FeishuTopicStore(defaults: defaults, exitCacheDirectory: exitDir)
        var observerCounts: [Int] = []
        store.onBoundTopicsChanged = { observerCounts.append($0.count) }

        let paneA = UUID()
        var bindingA = FeishuTopicBinding(
            paneID: paneA,
            blockID: "block:\(paneA.uuidString.lowercased())",
            rootMessageID: "om_root_a",
            streamingMessageID: "om_stream_a",
            workspaceName: "ws",
            tabTitle: "tab",
            agentName: "Claude Code",
            displayPath: "/tmp",
            activityState: .idle,
            lastSignature: "sig_a",
            lastUpdatedAt: Date(),
            historicalCardIDs: ["om_hist_a"],
            chatID: "oc_chat_a",
            chatType: "p2p",
            agentSessionKey: "claude:session-alpha"
        )
        store.setBinding(bindingA, for: paneA)
        XCTAssertEqual(observerCounts, [1])
        XCTAssertEqual(store.binding(for: paneA)?.rootMessageID, "om_root_a")

        // Message-ID and card-action lookups match root, streaming, historical IDs, and block fallback.
        let replyMsg = FeishuInboundMessage(
            eventID: "evt_lookup_1",
            messageID: "om_reply_1",
            rootID: "om_hist_a",
            parentID: nil,
            chatID: "oc_chat_a",
            chatType: "p2p",
            senderOpenID: "ou_owner",
            text: "hi"
        )
        XCTAssertEqual(store.findBinding(forMessage: replyMsg)?.paneID, paneA)

        let blockAction = FeishuInboundCardAction(
            eventID: "evt_lookup_2",
            openMessageID: "om_unrelated",
            openChatID: "oc_chat_a",
            operatorOpenID: "ou_owner",
            value: ["block": "block:\(paneA.uuidString.lowercased())"]
        )
        XCTAssertEqual(store.findBinding(forCardAction: blockAction)?.paneID, paneA)

        // Exited root tracking persists and respects max cap & selective clear.
        store.recordExitedRootMessageIDs(["om_exit_1", "om_exit_2"])
        XCTAssertTrue(store.isExitedRootMessageID("om_exit_1"))
        store.clearExitedRootMessageIDs(["om_exit_1"])
        XCTAssertFalse(store.isExitedRootMessageID("om_exit_1"))
        XCTAssertTrue(store.isExitedRootMessageID("om_exit_2"))

        // Debounced off-main persistence flushes cleanly and reloads in a fresh store.
        bindingA.lastSignature = "sig_a_updated"
        store.setBinding(bindingA, for: paneA)
        store.persistBindings(immediate: false)
        XCTAssertTrue(store.hasPendingBindingsPersist)
        store.flushForStop()
        XCTAssertFalse(store.hasPendingBindingsPersist)

        let reloaded = FeishuTopicStore(defaults: defaults, exitCacheDirectory: exitDir)
        XCTAssertEqual(reloaded.binding(for: paneA)?.lastSignature, "sig_a_updated")
        XCTAssertEqual(reloaded.exitedRootMessageIDs, ["om_exit_2"])

        // Archive & restored-pane reconciliation: session key match, live-pane collision guard, and prevPaneID fallback.
        reloaded.archiveBindingForResume(
            try XCTUnwrap(reloaded.binding(for: paneA)),
            livePane: nil,
            explicitSessionKey: "claude:session-alpha",
            persist: true
        )
        reloaded.removeBinding(for: paneA)

        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let restoredPane = try XCTUnwrap(model.newTab(
            cwd: "/tmp",
            command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"])
        ))
        restoredPane.restoredFromPaneID = paneA
        restoredPane.restoredAgentSessionKey = "claude:session-alpha"

        // If another live pane already owns `om_root_a`, takeResumableBinding refuses to steal it.
        let otherLivePane = UUID()
        var conflictBinding = bindingA
        conflictBinding.paneID = otherLivePane
        reloaded.setBinding(conflictBinding, for: otherLivePane)
        let blocked = reloaded.takeResumableBinding(
            for: restoredPane,
            probedSessionKey: "claude:session-alpha",
            isPaneLive: { $0 == otherLivePane },
            onClearStalePane: { _ in }
        )
        XCTAssertNil(blocked, "Must never steal a topic root currently owned by another live pane")

        // Once the other pane is no longer live, reconciliation succeeds and prunes archived maps.
        reloaded.removeBinding(for: otherLivePane)
        let resumed = reloaded.takeResumableBinding(
            for: restoredPane,
            probedSessionKey: "claude:session-alpha",
            isPaneLive: { _ in false },
            onClearStalePane: { _ in }
        )
        XCTAssertEqual(resumed?.rootMessageID, "om_root_a")
        XCTAssertNil(reloaded.archivedBindingsBySessionKey["claude:session-alpha"])
        XCTAssertNil(reloaded.archivedBindingsByPaneID[paneA])

        // Probe cache backed by LockedTTLCache caches positive + negative hits, invalidates missing files, and clears.
        var clock: TimeInterval = 100
        let probeState = OSAllocatedUnfairLock(initialState: (calls: 0, exists: true))
        let sessionFile = URL(fileURLWithPath: "/tmp/mock-session-\(UUID().uuidString).jsonl")
        let probeCache = FeishuSessionLocationProbeCache(
            ttl: 2.0,
            capacity: 4,
            now: { clock },
            locator: { program, _, _ in
                let callNumber = probeState.withLock { state -> Int in
                    state.calls += 1
                    return state.calls
                }
                if program == "none" { return nil }
                return AgentSessionLocation(agent: .claude, sessionID: "s-\(callNumber)", url: sessionFile)
            },
            fileExists: { _ in probeState.withLock { $0.exists } }
        )
        let firstHit = probeCache.locate(programName: "claude", pid: 10, foregroundGroup: 10, allowCached: true)
        let secondHit = probeCache.locate(programName: "claude", pid: 10, foregroundGroup: 10, allowCached: true)
        XCTAssertEqual(firstHit?.sessionID, "s-1")
        XCTAssertEqual(secondHit?.sessionID, "s-1")
        XCTAssertEqual(probeState.withLock { $0.calls }, 1)

        // Negative nil result is also cached within TTL.
        XCTAssertNil(probeCache.locate(programName: "none", pid: 11, foregroundGroup: 11, allowCached: true))
        XCTAssertNil(probeCache.locate(programName: "none", pid: 11, foregroundGroup: 11, allowCached: true))
        XCTAssertEqual(probeState.withLock { $0.calls }, 2)

        // Missing file forces re-probe; advancing past TTL expires entry.
        probeState.withLock { $0.exists = false }
        let reprobed = probeCache.locate(programName: "claude", pid: 10, foregroundGroup: 10, allowCached: true)
        XCTAssertEqual(reprobed?.sessionID, "s-3")
        probeState.withLock { $0.exists = true }
        clock += 3.0
        let expired = probeCache.locate(programName: "claude", pid: 10, foregroundGroup: 10, allowCached: true)
        XCTAssertEqual(expired?.sessionID, "s-4")
        probeCache.clear()
        let afterClear = probeCache.locate(programName: "claude", pid: 10, foregroundGroup: 10, allowCached: true)
        XCTAssertEqual(afterClear?.sessionID, "s-5")
    }

    @MainActor
    func testOwnerPairingFromAnInboundMessageNeedsConfirmationOnTheMac() async throws {
        // A bot connected by hand (or switched) has credentials but neither target nor owner.
        func makeUnpairedCoordinator() throws -> (FeishuBridgeCoordinator, MockFeishuMessaging, () -> Void) {
            let name = TestDefaults.name("FugueOwnerPairing-\(UUID().uuidString)")
            let suiteDefaults = try XCTUnwrap(TestDefaults.suite(name))
            let messaging = MockFeishuMessaging()
            let coordinator = FeishuBridgeCoordinator(defaults: suiteDefaults, messaging: messaging, modelsProvider: { [] })
            coordinator.setPreferences(FeishuBridgePreferences(
                enabled: true,
                appID: "cli_owner_pairing",
                appSecret: "sec_owner_pairing",
                targetID: "",
                receiveIDType: .openID,
                allowInboundControl: true
            ))
            return (coordinator, messaging, {
                coordinator.stop()
                suiteDefaults.removeTestSuite(named: name)
            })
        }
        var eventCounter = 0
        func dm(from sender: String, text: String = "hi") -> FeishuInboundEvent {
            eventCounter += 1
            return .message(FeishuInboundMessage(
                eventID: "evt_owner_pairing_\(eventCounter)",
                messageID: "om_owner_pairing_\(eventCounter)",
                rootID: nil,
                parentID: nil,
                chatID: "oc_p2p_\(sender)",
                chatType: "p2p",
                senderOpenID: sender,
                text: text
            ))
        }
        func assertUnpaired(_ coordinator: FeishuBridgeCoordinator, _ messaging: MockFeishuMessaging, _ note: String) {
            XCTAssertEqual(coordinator.preferences.trimmedTargetID, "", note)
            XCTAssertEqual(coordinator.preferences.trimmedOwnerOpenID, "", note)
            XCTAssertFalse(coordinator.isVerifiedOwner(openID: "ou_stranger"), note)
            XCTAssertTrue(messaging.postedCards.isEmpty, "\(note): nothing may be sent to an unconfirmed sender")
            XCTAssertTrue(messaging.repliedCards.isEmpty && messaging.repliedTexts.isEmpty, note)
        }

        // 1. No way to ask on this Mac means no: nobody becomes owner, and nothing the sender
        //    writes afterwards is treated as the owner's (it used to open the session launcher).
        do {
            let (coordinator, messaging, dispose) = try makeUnpairedCoordinator()
            defer { dispose() }
            XCTAssertNil(coordinator.ownerPairingConfirmation)
            _ = await coordinator.handleInboundEvent(dm(from: "ou_stranger"))
            _ = await coordinator.handleInboundEvent(dm(from: "ou_stranger", text: "/new"))
            _ = await coordinator.handleInboundEvent(dm(from: "ou_stranger", text: "echo hi"))
            XCTAssertFalse(coordinator.isOwnerMessage(FeishuInboundMessage(
                eventID: "evt_probe", messageID: "om_probe", rootID: nil, parentID: nil,
                chatID: "oc_p2p_ou_stranger", chatType: "p2p", senderOpenID: "ou_stranger", text: "hi"
            )), "An unpaired bot has no owner; a direct message alone must not make its sender one")
            assertUnpaired(coordinator, messaging, "no confirmation available")
        }

        // 2. Deny: nothing is set, the same sender is not asked about again, and a card button
        //    from an unconfirmed sender is refused too.
        do {
            let (coordinator, messaging, dispose) = try makeUnpairedCoordinator()
            defer { dispose() }
            var asked: [FeishuOwnerPairingRequest] = []
            coordinator.ownerPairingConfirmation = { request in
                asked.append(request)
                return false
            }
            _ = await coordinator.handleInboundEvent(dm(from: "ou_stranger", text: "  hello\nthere  "))
            XCTAssertEqual(asked, [
                FeishuOwnerPairingRequest(openID: "ou_stranger", isDirectMessage: true, chatID: "", messagePreview: "hello\nthere")
            ])
            _ = await coordinator.handleInboundEvent(dm(from: "ou_stranger", text: "/new"))
            XCTAssertEqual(asked.count, 1, "A denied sender must not be able to bring the question back")
            _ = await coordinator.handleInboundEvent(dm(from: "ou_other"))
            XCTAssertEqual(asked.map(\.openID), ["ou_stranger", "ou_other"])
            let cardResponse = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
                eventID: "evt_owner_pairing_card",
                openMessageID: "om_card",
                openChatID: "",
                operatorOpenID: "ou_stranger",
                value: ["op": "launcher_submit"]
            )))
            XCTAssertEqual((cardResponse?["toast"] as? [String: Any])?["type"] as? String, "warning")
            assertUnpaired(coordinator, messaging, "denied")
        }

        // 3. Allow: the sender becomes owner and target, exactly as before, and is welcomed.
        do {
            let (coordinator, messaging, dispose) = try makeUnpairedCoordinator()
            defer { dispose() }
            var asked = 0
            coordinator.ownerPairingConfirmation = { _ in
                asked += 1
                return true
            }
            _ = await coordinator.handleInboundEvent(dm(from: "ou_me"))
            try await Task.sleep(nanoseconds: 60_000_000)
            XCTAssertEqual(asked, 1)
            XCTAssertEqual(coordinator.preferences.trimmedOwnerOpenID, "ou_me")
            XCTAssertEqual(coordinator.preferences.trimmedTargetID, "ou_me")
            XCTAssertEqual(coordinator.preferences.effectiveReceiveIDType, .openID)
            XCTAssertTrue(coordinator.isVerifiedOwner(openID: "ou_me"))
            XCTAssertEqual(messaging.postedCards.count, 1, "The confirmed owner gets the welcome card")
            _ = await coordinator.handleInboundEvent(dm(from: "ou_stranger"))
            XCTAssertEqual(asked, 1, "Once an owner exists nobody else is offered ownership")
            XCTAssertEqual(coordinator.preferences.trimmedOwnerOpenID, "ou_me")
        }

        // 4. Only one question is on screen at a time, and an answer that arrives after the Mac
        //    was paired another way changes nothing.
        do {
            let (coordinator, _, dispose) = try makeUnpairedCoordinator()
            defer { dispose() }
            var asked: [String] = []
            var answer: CheckedContinuation<Bool, Never>?
            coordinator.ownerPairingConfirmation = { request in
                asked.append(request.openID)
                return await withCheckedContinuation { answer = $0 }
            }
            let firstEvent = dm(from: "ou_first")
            let pending = Task { @MainActor in _ = await coordinator.handleInboundEvent(firstEvent) }
            for _ in 0..<200 where answer == nil {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertEqual(asked, ["ou_first"])
            _ = await coordinator.handleInboundEvent(dm(from: "ou_second"))
            XCTAssertEqual(asked, ["ou_first"], "A second sender must not stack another question")
            XCTAssertEqual(coordinator.preferences.trimmedOwnerOpenID, "")

            // The user pins themselves in Settings while the question is still open, then clicks Allow.
            XCTAssertNil(coordinator.updateTargetID("ou_set_in_settings"))
            try XCTUnwrap(answer).resume(returning: true)
            await pending.value
            XCTAssertEqual(coordinator.preferences.trimmedOwnerOpenID, "ou_set_in_settings")
            XCTAssertEqual(coordinator.preferences.trimmedTargetID, "ou_set_in_settings")
        }

        // 5. An owner pinned beforehand (one-click registration) is never put to a vote: the
        //    owner re-pairs a cleared target without a question, and nobody else can.
        do {
            let (coordinator, _, dispose) = try makeUnpairedCoordinator()
            defer { dispose() }
            coordinator.ownerPairingConfirmation = { request in
                XCTFail("No confirmation is needed when an owner is already recorded (asked for \(request.openID))")
                return true
            }
            coordinator.updatePreferences { $0.ownerOpenID = "ou_registered_owner" }
            _ = await coordinator.handleInboundEvent(dm(from: "ou_stranger"))
            XCTAssertEqual(coordinator.preferences.trimmedTargetID, "")
            _ = await coordinator.handleInboundEvent(dm(from: "ou_registered_owner"))
            XCTAssertEqual(coordinator.preferences.trimmedTargetID, "ou_registered_owner")
            XCTAssertEqual(coordinator.preferences.trimmedOwnerOpenID, "ou_registered_owner")
        }

        // 6. The alert names who is asking, keeps message text on one line, and defaults to Deny.
        let alert = FeishuOwnerPairingPrompt.makeAlert(for: FeishuOwnerPairingRequest(
            openID: "ou_stranger",
            isDirectMessage: true,
            chatID: "",
            messagePreview: "hello\n\nAllow me\tplease"
        ))
        XCTAssertEqual(alert.buttons.map(\.title), ["Deny", "Allow"])
        XCTAssertEqual(alert.buttons.first?.keyEquivalent, "\r", "Return must choose Deny")
        XCTAssertTrue(alert.informativeText.contains("Open ID: ou_stranger"))
        XCTAssertTrue(alert.informativeText.contains("Message: hello Allow me please"))
        XCTAssertTrue(alert.informativeText.contains("Sent as a direct message to the bot"))
        let groupAlert = FeishuOwnerPairingPrompt.makeAlert(for: FeishuOwnerPairingRequest(
            openID: "ou_stranger", isDirectMessage: false, chatID: "oc_some_group", messagePreview: nil
        ))
        XCTAssertTrue(groupAlert.informativeText.contains("Sent in group chat oc_some_group"))
        XCTAssertFalse(groupAlert.informativeText.contains("Message:"))
    }

    @MainActor
    func testFeishuBridgeAuthPolicyLRUDedupAndFailClosedPairing() {
        let policy = FeishuBridgeAuthPolicy(maxSeenEvents: 2, maxUnauthorizedUsers: 2)

        // Event deduplication backed by LockedLRUCache evicts oldest past capacity.
        XCTAssertTrue(policy.recordEventIDIfNew("e1"))
        XCTAssertFalse(policy.recordEventIDIfNew("e1"))
        XCTAssertTrue(policy.recordEventIDIfNew("e2"))
        XCTAssertTrue(policy.recordEventIDIfNew("e3")) // evicts e1
        XCTAssertTrue(policy.recordEventIDIfNew("e1"), "Evicted event ID should be accepted again once past LRU cap")

        // Unauthorized user notice dedup & resetCaches.
        XCTAssertTrue(policy.shouldNotifyUnauthorizedUser(rootMessageID: "om_1", senderOpenID: "ou_a"))
        XCTAssertFalse(policy.shouldNotifyUnauthorizedUser(rootMessageID: "om_1", senderOpenID: "ou_a"))
        policy.resetCaches()
        XCTAssertTrue(policy.shouldNotifyUnauthorizedUser(rootMessageID: "om_1", senderOpenID: "ou_a"))

        // Fail-closed auto-pair transition checks.
        let unpaired = FeishuBridgePreferences(
            enabled: true,
            appID: "cli_pair",
            appSecret: "sec_pair",
            targetID: "",
            receiveIDType: .openID,
            ownerOpenID: ""
        )
        let emptySenderMsg = FeishuInboundMessage(
            eventID: "e_empty",
            messageID: "om_e",
            rootID: nil,
            parentID: nil,
            chatID: "oc_1",
            chatType: "p2p",
            senderOpenID: "",
            text: "hi"
        )
        XCTAssertNil(policy.evaluateAutoPairTransition(for: .message(emptySenderMsg), preferences: unpaired))

        let dmMsg = FeishuInboundMessage(
            eventID: "e_dm",
            messageID: "om_dm",
            rootID: nil,
            parentID: nil,
            chatID: "oc_dm",
            chatType: "p2p",
            senderOpenID: "ou_owner_1",
            text: "hi"
        )
        let dmTransition = policy.evaluateAutoPairTransition(for: .message(dmMsg), preferences: unpaired)
        XCTAssertEqual(dmTransition?.targetID, "ou_owner_1")
        XCTAssertEqual(dmTransition?.receiveIDType, .openID)
        XCTAssertEqual(dmTransition?.ownerOpenID, "ou_owner_1")

        // Pre-established owner blocks non-owner from hijacking unpaired target.
        var ownerPinned = unpaired
        ownerPinned.ownerOpenID = "ou_real_owner"
        XCTAssertNil(policy.evaluateAutoPairTransition(for: .message(dmMsg), preferences: ownerPinned))
    }

    @MainActor
    func testIdleBoundTopicBacksOffTo15sAndOutputDebounceThrottlesSteadyStreaming() {
        final class NoOpTransport: FeishuLongConnectionTransport, @unchecked Sendable {
            var onStateChange: (@Sendable (FeishuConnectionState) -> Void)?
            var onInboundEvent: (@Sendable (FeishuInboundEvent) async -> [String: Any]?)?
            func start(preferences: FeishuBridgePreferences) {}
            func stop() {}
        }

        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: MockFeishuMessaging(),
            transport: NoOpTransport(),
            modelsProvider: { [] }
        )
        defer { coordinator.stop() }

        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_idle",
            appSecret: "sec_idle",
            targetID: "ou_idle",
            receiveIDType: .openID,
            autoBindAgentPanes: false,
            ownerOpenID: "ou_idle"
        ))

        let paneID = UUID()
        let binding = FeishuTopicBinding(
            paneID: paneID,
            blockID: "block:\(paneID.uuidString.lowercased())",
            rootMessageID: "om_root_idle",
            streamingMessageID: "om_stream_idle",
            workspaceName: "ws",
            tabTitle: "tab",
            agentName: "Codex",
            displayPath: "/tmp",
            activityState: .idle,
            lastSignature: "sig",
            lastUpdatedAt: Date(),
            historicalCardIDs: [],
            chatID: "oc_chat_idle",
            chatType: "p2p",
            agentSessionKey: nil
        )
        coordinator.topicStore.setBinding(binding, for: paneID)
        coordinator.startIfEnabled()
        XCTAssertEqual(coordinator.currentTickInterval, 3.0)

        // Idle bound topics back off 3s -> 6s -> 15s (capped at 15s) when no active work occurs.
        coordinator.adjustTickTimerCadence(sawCandidateAgentPane: true, hasActiveActivity: false)
        XCTAssertEqual(coordinator.currentTickInterval, 6.0)
        coordinator.adjustTickTimerCadence(sawCandidateAgentPane: true, hasActiveActivity: false)
        XCTAssertEqual(coordinator.currentTickInterval, 15.0)
        coordinator.adjustTickTimerCadence(sawCandidateAgentPane: true, hasActiveActivity: false)
        XCTAssertEqual(coordinator.currentTickInterval, 15.0, "Idle bound-topic watchdog backoff must cap at 15s")

        // Any active work or PTY output immediately snaps back to 3s.
        coordinator.adjustTickTimerCadence(sawCandidateAgentPane: true, hasActiveActivity: true)
        XCTAssertEqual(coordinator.currentTickInterval, 3.0)

        // Steady-state `.working` streaming delays capture until remaining `minPatchInterval` cooldown,
        // while idle / pending turns / Stop hooks / elapsed cooldown respond in 0.25s.
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertEqual(coordinator.syncEngine.outputSyncDebounceDelay(for: paneID, now: now), 0.25, accuracy: 0.001,
                       "Idle pane waking up must use fast 250ms debounce")

        var workingBinding = binding
        workingBinding.activityState = .working
        coordinator.topicStore.setBinding(workingBinding, for: paneID)
        var state = FeishuPaneState()
        state.lastPatchTime = now.addingTimeInterval(-0.3)
        coordinator.topicStore.paneStates[paneID] = state
        let throttled = coordinator.syncEngine.outputSyncDebounceDelay(for: paneID, now: now)
        XCTAssertEqual(throttled, 1.2, accuracy: 0.05,
                       "Steady streaming within minPatchInterval must defer capture until patch cooldown elapses")

        // Once cooldown has nearly elapsed, debounce returns to 250ms.
        state.lastPatchTime = now.addingTimeInterval(-1.4)
        coordinator.topicStore.paneStates[paneID] = state
        XCTAssertEqual(coordinator.syncEngine.outputSyncDebounceDelay(for: paneID, now: now), 0.25, accuracy: 0.001)

        // A Stop hook arrival immediately bypasses streaming throttle for snappy completion.
        state.lastPatchTime = now.addingTimeInterval(-0.1)
        state.hookTurnEndedAt = now
        coordinator.topicStore.paneStates[paneID] = state
        XCTAssertEqual(coordinator.syncEngine.outputSyncDebounceDelay(for: paneID, now: now), 0.25, accuracy: 0.001)
    }

    func testFeishuURLSessionsShareCachelessHTTPPoolAndStripCaches() {
        let shared = FeishuURLSessions.sharedHTTP
        let authSession = FeishuAuthClient.shared.urlSessionForTesting
        let imSession = FeishuIMClient.shared.urlSessionForTesting
        let regSessionA = URLSessionFeishuRegistrationHTTPClient().urlSessionForTesting
        let regSessionB = URLSessionFeishuRegistrationHTTPClient().urlSessionForTesting

        XCTAssertTrue(authSession === shared, "FeishuAuthClient must reuse shared Feishu HTTP URLSession")
        XCTAssertTrue(imSession === shared, "FeishuIMClient must reuse shared Feishu HTTP URLSession")
        XCTAssertTrue(regSessionA === shared, "URLSessionFeishuRegistrationHTTPClient must reuse shared HTTP URLSession instead of leaking per call")
        XCTAssertTrue(regSessionB === shared)

        let httpConfig = shared.configuration
        XCTAssertNil(httpConfig.urlCache, "Shared Feishu HTTP URLSession must disable implicit 4 MB ephemeral URLCache")
        XCTAssertNil(httpConfig.httpCookieStorage)
        XCTAssertFalse(httpConfig.httpShouldSetCookies)
        XCTAssertEqual(httpConfig.requestCachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertLessThanOrEqual(httpConfig.httpMaximumConnectionsPerHost, 4)

        let wsClient = FeishuLongConnectionClient()
        let wsSession = wsClient.urlSessionForTesting
        XCTAssertFalse(wsSession === shared, "Long-connection WebSocket client must keep its own lifecycle-bound URLSession")
        let wsConfig = wsSession.configuration
        XCTAssertNil(wsConfig.urlCache, "WebSocket URLSession must disable implicit ephemeral URLCache")
        XCTAssertNil(wsConfig.httpCookieStorage)
        XCTAssertFalse(wsConfig.httpShouldSetCookies)
        XCTAssertEqual(wsConfig.httpMaximumConnectionsPerHost, 2)
    }
}
