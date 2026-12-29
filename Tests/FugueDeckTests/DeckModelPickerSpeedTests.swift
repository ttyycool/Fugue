import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// Codex's speeds (service tiers) in the model picker: remembered per conversation, sent with each
/// `turn/start` of a thread on Deck's app-server once picked (not with steering), applied at the
/// start of a new conversation, back to the standard speed for a model without the picked tier.
/// And the picker itself: picks never close it, no Plan row, the same size for every agent.
@MainActor
final class DeckModelPickerSpeedTests: XCTestCase {
    private let fast = DeckServiceTier(id: "priority", name: "Fast", description: "2x speed, increased usage")

    private var codexModels: [DeckAppServerModel] {
        [
            DeckAppServerModel(id: "gpt-6.2-sol", model: "gpt-6.2-sol", displayName: "GPT-6.2-Sol",
                               supportedEfforts: ["low", "medium", "high"].map { DeckReasoningEffortOption(effort: $0) },
                               defaultEffort: "medium", isDefault: true, serviceTiers: [fast]),
            DeckAppServerModel(id: "gpt-6.2-max", model: "gpt-6.2-max", displayName: "GPT-6.2-Max",
                               supportedEfforts: ["medium", "high"].map { DeckReasoningEffortOption(effort: $0) },
                               defaultEffort: "high")
        ]
    }

    // MARK: - Store: per conversation, fallback, what is shown

    func testTheSpeedIsRememberedPerConversationAndFallsBackForAModelWithoutIt() {
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        store.selectAppServerThread(provider: .codex, threadID: "codex-demo-1")
        let first = try! XCTUnwrap(store.activeThreadKey)
        XCTAssertEqual(store.composerSpeedControl, .enabled, "GPT-6.2-Sol lists Fast")
        XCTAssertEqual(store.effectiveComposerServiceTiers.map(\.id), ["priority"])
        XCTAssertEqual(store.effectiveComposerServiceTier, "default", "nothing picked or reported: Standard")
        XCTAssertFalse(store.composerRunsFasterThanStandard)

        store.selectComposerServiceTier("priority")
        XCTAssertEqual(store.serviceTierByThread[first], "priority")
        XCTAssertEqual(store.effectiveComposerServiceTier, "priority")
        XCTAssertTrue(store.composerRunsFasterThanStandard, "the chip shows ⚡")

        // Another conversation has its own (GPT-6.2-Max lists no tier: no speed control).
        store.selectAppServerThread(provider: .codex, threadID: "codex-demo-2")
        XCTAssertEqual(store.composerSpeedControl, .hidden)
        XCTAssertEqual(store.effectiveComposerServiceTier, "default")
        XCTAssertFalse(store.composerRunsFasterThanStandard)

        store.selectAppServerThread(provider: .codex, threadID: "codex-demo-1")
        XCTAssertEqual(store.effectiveComposerServiceTier, "priority", "back to the first: still Fast")

        // A model without the tier: back to Standard, which its next turn asks for.
        store.selectComposerModel("gpt-6.2-max")
        XCTAssertEqual(store.serviceTierByThread[first], "default")
        XCTAssertEqual(store.composerSpeedControl, .hidden)
        store.selectComposerModel("gpt-6.2-sol")
        XCTAssertEqual(store.effectiveComposerServiceTier, "default", "not Fast again by itself")
    }

    /// A Codex in a terminal of its own (not on the server's app-server): the chip follows the speed
    /// it runs on, `/fast` typed there included, over the one it was started with (user report
    /// 2026-12-28: a tab in Fast showed no ⚡).
    func testACodexInATerminalOfItsOwnShowsTheSpeedItRunsOn() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        server.setListedFeatures(MockLocalControlServer.serverFeatures + [DeckServerFeatureName.agentStatus])
        server.seedSession(
            id: "session:s", label: "repo",
            windows: [.init(id: "window:w-1", label: "w", blockID: "block:b-1", programName: "codex",
                            title: "Codex", cwd: "/tmp", statusState: "idle")],
            captureText: "› Ask Codex to do anything\n\n  GPT-6.2-Sol high fast · /tmp")
        server.serverReplies["agent.status"] = { _ in .success(["agent": "codex", "service_tier": "priority"]) }
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { store.shutdownAllTransports() }
        store.appServerRuntimes = []
        store.discoveredModelsByAgent[.codex] = codexModels
        await store.connectHost(id: DeckHostConfig.localMac.id)
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: "session:s", windowID: "window:w-1")
        await store.refreshActiveBlockDetails()
        let key = try XCTUnwrap(store.activeThreadKey)
        XCTAssertEqual(store.effectiveComposerSelectedModelID, "gpt-6.2-sol", "the footer still names the model")
        XCTAssertEqual(store.effectiveComposerServiceTier, "priority")
        XCTAssertTrue(store.composerRunsFasterThanStandard, "the chip shows ⚡")
        XCTAssertEqual(store.composerSpeedControl, .disabled(DeckStore.speedUnavailableReason))

        // Started in Fast from here, then switched back in the terminal.
        store.serviceTierByThread[key] = "priority"
        server.serverReplies["agent.status"] = { _ in .success(["agent": "codex", "service_tier": "default"]) }
        store.terminalServiceTierReadAt = [:]
        await store.refreshActiveBlockDetails()
        XCTAssertFalse(store.composerRunsFasterThanStandard)

        // A server that does not say leaves it.
        server.serverReplies["agent.status"] = { _ in .success([:]) }
        store.terminalServiceTierReadAt = [:]
        await store.refreshActiveBlockDetails()
        XCTAssertEqual(store.appServerServiceTierByThread[key], "default")
    }

    func testWhatTheThreadReportsIsShownUntilAPick() {
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        store.selectAppServerThread(provider: .codex, threadID: "codex-demo-1")
        let key = try! XCTUnwrap(store.activeThreadKey)
        store.handleAppServerNotification(provider: .codex, method: "thread/settings/updated", params: [
            "threadId": "codex-demo-1",
            "threadSettings": ["approvalPolicy": "on-request", "sandboxPolicy": ["type": "workspaceWrite"], "serviceTier": "priority"]
        ])
        XCTAssertEqual(store.appServerServiceTierByThread[key], "priority")
        XCTAssertEqual(store.effectiveComposerServiceTier, "priority", "reported by the thread")
        XCTAssertNil(store.serviceTierByThread[key], "nothing picked: no speed goes with a turn")
        store.selectComposerServiceTier("default")
        XCTAssertEqual(store.effectiveComposerServiceTier, "default", "the pick wins")

        XCTAssertEqual(DeckAppServerClient.reportedServiceTier(from: ["serviceTier": NSNull()]), "default")
        XCTAssertEqual(DeckAppServerClient.reportedServiceTier(from: ["serviceTier": "priority"]), "priority")
        XCTAssertNil(DeckAppServerClient.reportedServiceTier(from: ["model": "x"]), "not said")
    }

    func testADraftKeepsItsSpeedAndOtherAgentsHaveNone() {
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        store.beginDraft(hostID: DeckHostConfig.localMac.id, cwd: "/tmp", agent: .codex)
        store.selectProviderModel(agent: .codex, modelID: "gpt-6.2-sol")
        XCTAssertEqual(store.composerSpeedControl, .enabled)
        store.selectComposerServiceTier("priority")
        XCTAssertEqual(store.activeDraft?.serviceTier, "priority")
        XCTAssertEqual(store.effectiveComposerServiceTier, "priority")

        store.selectProviderModel(agent: .claude, modelID: "opus")
        XCTAssertEqual(store.composerSpeedControl, .hidden, "Claude Code: no speed here")
        XCTAssertEqual(store.activeDraft?.serviceTier, "default", "the Codex speed does not carry over")
        store.selectComposerServiceTier("priority")
        XCTAssertEqual(store.activeDraft?.serviceTier, "default", "nothing to pick for Claude")
    }

    // MARK: - What goes to the app-server

    private func codexStore(log: AppServerRequestLog, resumeTier: Any? = nil) -> (DeckStore, DeckAppServerClient) {
        let store = DeckStore(autoStart: false)
        if let idx = store.appServerRuntimes.firstIndex(where: { $0.provider == .codex }) {
            store.appServerRuntimes[idx].isAvailable = true
            store.appServerRuntimes[idx].executablePath = "/usr/bin/false"
            store.appServerRuntimes[idx].isConnected = true
            store.appServerRuntimes[idx].models = codexModels
            store.appServerRuntimes[idx].threads = [DeckAppServerThreadSummary(provider: .codex, threadID: "th-1", cwd: "/tmp", model: "gpt-6.2-sol")]
        }
        var resume: [String: Any] = ["approvalPolicy": "on-request", "sandbox": ["type": "workspaceWrite"]]
        if let resumeTier { resume["serviceTier"] = resumeTier }
        let client = makeStubCodexClient(log: log, resumePermissions: resume)
        client.onThreadServiceTier = { threadID, tier in
            Task { @MainActor in
                store.noteReportedServiceTier(tier, threadKey: DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: threadID))
            }
        }
        store.appServerClients[.codex] = client
        // This Mac's server does not host the app-server: Deck's own runs Codex.
        store.directServerFeatures[DeckHostConfig.localMac.id] = []
        return (store, client)
    }

    private func send(_ store: DeckStore, _ text: String) {
        if let key = store.activeThreadKey { store.threadActivityByKey[key] = .idle }
        store.setDraftText(text, for: store.activeComposerKey)
        store.sendComposerMessage()
    }

    func testATurnCarriesTheSpeedOnlyOnceOneIsPickedAndSteeringNone() async throws {
        let log = AppServerRequestLog()
        let (store, _) = codexStore(log: log, resumeTier: "priority")
        defer { store.shutdownAllTransports() }
        store.selectAppServerThread(provider: .codex, threadID: "th-1")
        let key = try XCTUnwrap(store.activeThreadKey)
        try await waitUntil { store.appServerServiceTierByThread[key] != nil }
        XCTAssertEqual(store.effectiveComposerServiceTier, "priority", "what thread/resume reported")

        send(store, "一")
        try await waitUntil { log.all("turn/start").count == 1 }
        XCTAssertNil(log.all("turn/start")[0]["serviceTier"], "nothing picked: the thread keeps its speed")

        store.selectComposerServiceTier("default")
        send(store, "二")
        try await waitUntil { log.all("turn/start").count == 2 }
        XCTAssertEqual(log.all("turn/start")[1]["serviceTier"] as? String, "default", "标准")

        store.selectComposerServiceTier("priority")
        send(store, "三")
        try await waitUntil { log.all("turn/start").count == 3 }
        XCTAssertEqual(log.all("turn/start")[2]["serviceTier"] as? String, "priority", "Fast, on every turn")
        send(store, "四")
        try await waitUntil { log.all("turn/start").count == 4 }
        XCTAssertEqual(log.all("turn/start")[3]["serviceTier"] as? String, "priority")

        // Steering into a running turn carries none.
        store.threadActivityByKey[key] = .working
        store.activeTurnIDByThread[key] = "turn-4"
        store.setDraftText("五", for: store.activeComposerKey)
        store.sendComposerMessage()
        try await waitUntil { log.all("turn/steer").count == 1 }
        XCTAssertNil(log.all("turn/steer")[0]["serviceTier"])

        // A model without Fast: the next turn asks for the standard speed.
        store.selectComposerModel("gpt-6.2-max")
        store.activeTurnIDByThread[key] = nil
        send(store, "六")
        try await waitUntil { log.all("turn/start").count == 5 }
        XCTAssertEqual(log.all("turn/start")[4]["model"] as? String, "gpt-6.2-max")
        XCTAssertEqual(log.all("turn/start")[4]["serviceTier"] as? String, "default")
    }

    func testANewCodexConversationStartsWithThePickedSpeed() async throws {
        let log = AppServerRequestLog()
        let (store, _) = codexStore(log: log)
        defer { store.shutdownAllTransports() }
        store.beginDraft(hostID: DeckHostConfig.localMac.id, cwd: "/tmp", agent: .codex)
        store.selectProviderModel(agent: .codex, modelID: "gpt-6.2-sol")
        store.selectComposerServiceTier("priority")
        store.setDraftText("开始", for: store.activeComposerKey)
        store.sendComposerMessage()
        try await waitUntil { log.all("turn/start").count == 1 }
        let start = try XCTUnwrap(log.all("thread/start").first)
        XCTAssertEqual(start["serviceTier"] as? String, "priority", "thread/start carries it")
        XCTAssertEqual(log.all("turn/start")[0]["serviceTier"] as? String, "priority")
        let key = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "th-new")
        XCTAssertEqual(store.serviceTierByThread[key], "priority", "remembered for the conversation")
    }

    func testANewConversationWithoutAPickAsksForNoSpeed() async throws {
        let log = AppServerRequestLog()
        let (store, _) = codexStore(log: log)
        defer { store.shutdownAllTransports() }
        store.beginDraft(hostID: DeckHostConfig.localMac.id, cwd: "/tmp", agent: .codex)
        store.setDraftText("开始", for: store.activeComposerKey)
        store.sendComposerMessage()
        try await waitUntil { log.all("turn/start").count == 1 }
        XCTAssertNil(try XCTUnwrap(log.all("thread/start").first)["serviceTier"])
        XCTAssertNil(log.all("turn/start")[0]["serviceTier"])
    }

    func testTurnStartParamsWithAndWithoutASpeed() async throws {
        let log = AppServerRequestLog()
        let client = makeStubCodexClient(log: log)
        _ = try await client.startTurn(threadID: "t", text: "hi", model: "gpt-6.2-sol", effort: "high", accessMode: nil, planMode: false)
        _ = try await client.startTurn(threadID: "t", text: "hi", model: "gpt-6.2-sol", effort: "high", accessMode: nil, planMode: false,
                                       serviceTier: "priority")
        XCTAssertNil(log.all("turn/start")[0]["serviceTier"])
        XCTAssertEqual(log.all("turn/start")[1]["serviceTier"] as? String, "priority")
        _ = try await client.startThread(cwd: "/tmp", model: "gpt-6.2-sol", accessMode: .workspaceWrite)
        _ = try await client.startThread(cwd: "/tmp", model: "gpt-6.2-sol", accessMode: .workspaceWrite, serviceTier: "default")
        XCTAssertNil(log.all("thread/start")[0]["serviceTier"])
        XCTAssertEqual(log.all("thread/start")[1]["serviceTier"] as? String, "default")
    }

    // MARK: - Launching in a terminal tab (`agent.launch`, Deck's own command line)

    func testATerminalLaunchCarriesFastMode() {
        let fastLaunch = DeckAgentLaunch.make(agent: .codex, modelID: "gpt-6.2-sol", effort: "high",
                                              claudeMode: .bypassPermissions, serviceTier: "priority")
        let params = fastLaunch.launchParams(target: .newSession, cwd: "/tmp", label: nil, sessionLabel: nil, focus: false)
        XCTAssertEqual(params["speed"] as? String, "priority", "the server's `speed`")
        XCTAssertEqual(params["fast_mode"] as? Bool, true, "and Fast for a server without `speed`")
        XCTAssertTrue(fastLaunch.command.contains("service_tier=\"priority\""), "\(fastLaunch.command)")

        let flex = DeckAgentLaunch.make(agent: .codex, modelID: "gpt-6.2-sol", effort: nil,
                                        claudeMode: .bypassPermissions, serviceTier: "flex")
        let flexParams = flex.launchParams(target: .newSession, cwd: nil, label: nil, sessionLabel: nil, focus: false)
        XCTAssertEqual(flexParams["speed"] as? String, "flex")
        XCTAssertNil(flexParams["fast_mode"], "fast_mode means priority only")
        XCTAssertTrue(flex.command.contains("service_tier=\"flex\""))

        for tier in [nil, "default"] as [String?] {
            let plain = DeckAgentLaunch.make(agent: .codex, modelID: "gpt-6.2-sol", effort: "high",
                                             claudeMode: .bypassPermissions, serviceTier: tier)
            let plainParams = plain.launchParams(target: .newSession, cwd: nil, label: nil, sessionLabel: nil, focus: false)
            XCTAssertNil(plainParams["fast_mode"])
            XCTAssertNil(plainParams["speed"], "the standard speed asks for nothing")
            XCTAssertFalse(plain.command.contains { $0.hasPrefix("service_tier") })
        }
        let claude = DeckAgentLaunch.make(agent: .claude, modelID: "opus", effort: "high",
                                          claudeMode: .bypassPermissions, serviceTier: "priority")
        XCTAssertNil(claude.launchParams(target: .newSession, cwd: nil, label: nil, sessionLabel: nil, focus: false)["fast_mode"],
                     "a Codex speed is not Claude's fast mode")
    }

    // MARK: - Codex tabs on this Mac's server's app-server

    func testAHostedPromptCarriesTheSpeedAsAppServerPromptsSpeed() {
        let withSpeed = DeckServerClient.appServerPromptParams(blockID: "b", text: "hi", speed: "priority")
        XCTAssertEqual(withSpeed["speed"] as? String, "priority")
        XCTAssertEqual(withSpeed["block_id"] as? String, "b")
        XCTAssertNil(withSpeed["images"])
        let standard = DeckServerClient.appServerPromptParams(blockID: "b", text: "hi", images: ["/tmp/a.png"], speed: "default")
        XCTAssertEqual(standard["speed"] as? String, "default", "标准 is asked for explicitly")
        XCTAssertEqual(standard["images"] as? [String], ["/tmp/a.png"])
        XCTAssertNil(DeckServerClient.appServerPromptParams(blockID: "b", text: "hi")["speed"], "nothing picked")
    }

    func testTheHostedThreadsServiceTierIsRead() {
        XCTAssertEqual(DeckStore.hostedServiceTier(fromThread: ["model": "gpt-6.2-sol", "service_tier": "priority"]), "priority")
        XCTAssertEqual(DeckStore.hostedServiceTier(fromThread: ["service_tier": "default"]), "default")
        XCTAssertNil(DeckStore.hostedServiceTier(fromThread: ["model": "gpt-6.2-sol"]), "not said until a tier was named")
        XCTAssertNil(DeckStore.hostedServiceTier(fromThread: nil), "not attached")
    }

    /// A Codex tab on this Mac's server's app-server: the speed can be picked; a new turn's prompt
    /// carries it (the standard one too, once picked), a prompt into a running turn none, and the
    /// thread's own tier shows until a pick.
    func testAHostedCodexTabTakesASpeedForItsNewTurns() throws {
        let store = DeckStore(autoStart: false)
        let local = DeckHostConfig.localMac.id
        let block = DeckBlockSnapshot(
            block_id: "block:h", window_id: "window:h", session_id: "session:h", title: "Codex", label: nil,
            program_name: "codex", cwd: "/tmp", cols: 80, rows: 24, pid: 1, foreground_group: 1,
            starting: false, exited: nil, output_seq: 1, statuses: [:]
        )
        let window = DeckWindowSnapshot(window_id: "window:h", session_id: "session:h", label: "h", focused_block_id: block.block_id, blocks: [block])
        let session = DeckSessionSnapshot(session_id: "session:h", label: "", cwd: "/tmp", active_window_id: window.window_id, revision: 0, windows: [window])
        store.hosts = [DeckHostRuntime(config: .localMac, isConnected: true, sessions: [session], allSessions: [session])]
        store.discoveredModelsByAgent[.codex] = codexModels
        store.selectThread(hostID: local, sessionID: session.session_id, windowID: window.window_id)
        let key = try XCTUnwrap(store.activeThreadKey)
        XCTAssertEqual(DeckStore.hostedThreadKey(block), key)
        store.selectedModelByThread[key] = "gpt-6.2-sol"
        XCTAssertEqual(store.currentThreadAgentPreset, .codex)
        XCTAssertEqual(store.composerSpeedControl, .disabled(DeckStore.speedUnavailableReason), "not known to be hosted yet")

        store.directServerFeatures[local] = [DeckServerFeatureName.codexAppServer]
        store.blockTransportByID[block.block_id] = .fugueServer(hostID: local)
        XCTAssertTrue(store.isActiveThreadHostedCodex)
        XCTAssertEqual(store.composerSpeedControl, .enabled)
        XCTAssertNil(store.hostedTurnServiceTier(block: block), "nothing picked: no speed")

        store.noteReportedServiceTier("priority", threadKey: key)
        XCTAssertEqual(store.effectiveComposerServiceTier, "priority", "what the server reports for the thread")
        XCTAssertNil(store.hostedTurnServiceTier(block: block), "still nothing picked")

        store.selectComposerServiceTier("default")
        XCTAssertEqual(store.effectiveComposerServiceTier, "default")
        XCTAssertEqual(store.hostedTurnServiceTier(block: block), "default")
        store.selectComposerServiceTier("priority")
        XCTAssertEqual(store.hostedTurnServiceTier(block: block), "priority")

        store.threadActivityByKey[key] = .working
        XCTAssertNil(store.hostedTurnServiceTier(block: block), "steered into the running turn: none")
        store.threadActivityByKey[key] = .idle

        store.selectedModelByThread[key] = "gpt-6.2-max"
        XCTAssertEqual(store.hostedTurnServiceTier(block: block), "default", "a model without Fast asks for the standard speed")
    }

    // MARK: - A server's agent.catalog

    func testTheServersCatalogCarriesSpeeds() throws {
        let json = #"""
        {"platform":"macos","agents":[
          {"id":"codex","installed":true,"models":[
            {"id":"gpt-6.2-sol","label":"GPT-6.2-Sol","efforts":["low","high"],"is_default":true,
             "speeds":[{"id":"priority","name":"Fast","description":"1.5x speed"}],"default_speed":null},
            {"id":"gpt-6.2-max","label":"GPT-6.2-Max","efforts":["high"],"speeds":[]},
            {"id":"gpt-6.2-mini","label":"GPT-6.2-Mini","efforts":["low"]}
          ]}
        ]}
        """#
        let catalog = try JSONDecoder().decode(DeckServerAgentCatalog.self, from: Data(json.utf8))
        let models = try XCTUnwrap(catalog.models(for: .codex))
        XCTAssertEqual(models[0].serviceTiers, [DeckServiceTier(id: "priority", name: "Fast", description: "1.5x speed")])
        XCTAssertNil(models[0].defaultServiceTier)
        XCTAssertEqual(models[1].serviceTiers, [])
        XCTAssertEqual(models[2].serviceTiers, [], "no speeds field: none")
    }

    // MARK: - The picker

    func testPicksNeverCloseThePicker() {
        let store = DeckStore(autoStart: false)
        store.beginDraft(hostID: DeckHostConfig.localMac.id, cwd: "/tmp", agent: .claude)
        store.modelPickerOpen = true
        store.pickModelInPicker(agent: .claude, modelID: "opus", alreadySelected: false)
        XCTAssertEqual(store.effectiveComposerSelectedModelID, "opus")
        XCTAssertTrue(store.modelPickerOpen)
        store.pickEffortInPicker("max")
        XCTAssertEqual(store.effectiveComposerEffort, "max")
        XCTAssertTrue(store.modelPickerOpen, "a level does not close it")
        store.pickModelInPicker(agent: .claude, modelID: "opus", alreadySelected: true)
        XCTAssertTrue(store.modelPickerOpen, "nor a second click on the model in use")
        XCTAssertEqual(store.effectiveComposerEffort, "max")
        store.pickModelInPicker(agent: .claude, modelID: "haiku", alreadySelected: false)
        XCTAssertEqual(store.effectiveComposerSelectedModelID, "haiku")
        XCTAssertTrue(store.modelPickerOpen, "nor a model without levels")
    }

    func testCommandDigitsPickTheRowsShown() {
        let store = DeckStore(autoStart: false)
        store.beginDraft(hostID: DeckHostConfig.localMac.id, cwd: "/tmp", agent: .claude)
        let items = store.modelsForPicker(agent: .claude)
        XCTAssertGreaterThan(items.count, 2)
        store.modelPickerShortcutItems = Array(items.prefix(9))
        XCTAssertFalse(store.pickModelByShortcut(2), "the picker is closed")
        store.modelPickerOpen = true
        XCTAssertTrue(store.pickModelByShortcut(2))
        XCTAssertTrue(store.isPickerItemSelected(items[1]))
        XCTAssertTrue(store.modelPickerOpen)
        XCTAssertFalse(store.pickModelByShortcut(items.count + 1), "no such row")
    }

    func testShowMoreKeepsHiddenModelsAndLongListsBack() {
        let hidden = Set(["h1", "h2"])
        let short = ["a", "b", "h1", "c"]
        let split = DeckModelPickerPopover.splitForShowMore(short) { hidden.contains($0) }
        XCTAssertEqual(split.shown, ["a", "b", "c"])
        XCTAssertEqual(split.more, ["h1"])
        let long = (1...11).map { "m\($0)" } + ["h2"]
        let longSplit = DeckModelPickerPopover.splitForShowMore(long) { hidden.contains($0) }
        XCTAssertEqual(longSplit.shown, (1...8).map { "m\($0)" })
        XCTAssertEqual(longSplit.more, ["m9", "m10", "m11", "h2"])
    }

    /// The picker has the same size for a Codex thread on the app-server (speed and permission
    /// controls in its bottom bar) and for a Claude Code draft (an empty bar). (No Plan row:
    /// `DeckComposerAccessibilityTests.testThePickerHasNoDoneButton`.)
    func testThePickerKeepsItsSize() {
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        store.selectAppServerThread(provider: .codex, threadID: "codex-demo-1")
        XCTAssertTrue(store.effectiveComposerIsAppServer)
        let codexSize = fittingSize(of: DeckModelPickerPopover(store: store, palette: .light))

        let claude = DeckStore(autoStart: false)
        claude.beginDraft(hostID: DeckHostConfig.localMac.id, cwd: "/tmp", agent: .claude)
        XCTAssertFalse(claude.effectiveComposerIsAppServer)
        let claudeSize = fittingSize(of: DeckModelPickerPopover(store: claude, palette: .light))

        XCTAssertEqual(codexSize.width, DeckModelPickerPopover.width, accuracy: 0.5)
        XCTAssertEqual(codexSize.height, DeckModelPickerPopover.totalHeight, accuracy: 0.5)
        XCTAssertEqual(claudeSize.width, codexSize.width, accuracy: 0.5)
        XCTAssertEqual(claudeSize.height, codexSize.height, accuracy: 0.5)
    }

    /// A hosting view measured without a window: nothing is shown.
    private func fittingSize<V: View>(of view: V) -> CGSize {
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        hosting.layoutSubtreeIfNeeded()
        return hosting.fittingSize
    }
}
