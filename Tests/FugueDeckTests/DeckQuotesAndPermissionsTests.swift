import XCTest
@testable import FugueDeck

/// Requests an app-server stub received, in order.
final class AppServerRequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(method: String, params: [String: Any])] = []

    func append(_ method: String, _ params: [String: Any]) {
        lock.lock(); entries.append((method, params)); lock.unlock()
    }

    func all(_ method: String) -> [[String: Any]] {
        lock.lock(); defer { lock.unlock() }
        return entries.filter { $0.method == method }.map(\.params)
    }
}

/// A Codex app-server client answering from a script instead of a server process.
@MainActor
func makeStubCodexClient(
    log: AppServerRequestLog,
    resumePermissions: [String: Any] = ["approvalPolicy": "on-request", "sandbox": ["type": "workspaceWrite"]]
) -> DeckAppServerClient {
    let client = DeckAppServerClient(provider: .codex, executablePath: "/usr/bin/false")
    client.stubResponder = { method, params in
        log.append(method, params)
        switch method {
        case "thread/start":
            return ["thread": ["id": "th-new", "cwd": "/tmp"], "approvalPolicy": "on-request", "sandbox": ["type": "workspaceWrite"]]
        case "thread/resume":
            var reply = resumePermissions
            reply["thread"] = ["id": (params["threadId"] as? String) ?? "", "cwd": "/tmp", "turns": [[String: Any]]()]
            return reply
        case "thread/read":
            return ["thread": ["id": (params["threadId"] as? String) ?? "", "cwd": "/tmp", "turns": [[String: Any]]()]]
        case "turn/start":
            return ["turn": ["id": "turn-\(log.all("turn/start").count)"]]
        default:
            return [:]
        }
    }
    return client
}

@MainActor
func waitUntil(_ timeout: TimeInterval = 8, _ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition(), Date() < deadline {
        try await Task.sleep(nanoseconds: 50_000_000)
    }
}

/// 引用 reaches the agent that gets the prompt, saying who wrote the passage and, when that agent
/// did not hold the conversation (an agent switch, another thread), where it comes from.
@MainActor
final class DeckQuoteDeliveryTests: XCTestCase {
    private let claudeSessionID = "session:qqqqqqqq-qqqq-qqqq-qqqq-qqqqqqqqqqqq"

    func testTheHeadingSaysWhoWroteItAndWhereItIsFrom() {
        let claude = DeckQuoteSource(threadKey: "A", threadTitle: "fix-login", agentName: "Claude Code")
        let reply = DeckQuote(text: "x", author: "Claude Code", isExcerpt: false, source: claude)
        let excerpt = DeckQuote(text: "x", author: "Claude Code", isExcerpt: true, source: claude)
        let mine = DeckQuote(text: "x", author: "你", isExcerpt: false, source: claude)
        var earlier = claude
        earlier.isEarlierAgent = true
        let carried = DeckQuote(text: "x", author: "Claude Code", isExcerpt: false, source: earlier)

        let sameThread = DeckQuoteDestination(threadKey: "A", agentName: "Claude Code")
        // English whatever the UI language (user decision 2026-12-19).
        XCTAssertEqual(deckQuoteHeading(reply, destination: sameThread), "Quoting Claude Code's reply:")
        XCTAssertEqual(deckQuoteHeading(excerpt, destination: sameThread), "Quoting part of Claude Code's reply:")
        XCTAssertEqual(deckQuoteHeading(mine, destination: sameThread), "Quoting my earlier message:")
        XCTAssertEqual(deckQuoteHeading(DeckQuote(text: "x", author: "你", isExcerpt: true, source: claude), destination: sameThread),
                       "Quoting part of my earlier message:")
        // The record an earlier agent left in the thread (the tab kept its key across the switch).
        XCTAssertEqual(
            deckQuoteHeading(carried, destination: DeckQuoteDestination(threadKey: "A", agentName: "Codex")),
            "Quoting Claude Code's reply (from this conversation with Claude Code, before the agent was switched):"
        )
        // Sent with the switch itself: the thread being replaced is the earlier agent's.
        XCTAssertEqual(
            deckQuoteHeading(reply, destination: DeckQuoteDestination(threadKey: nil, agentName: "Codex", switchedFromThreadKey: "A")),
            "Quoting Claude Code's reply (from this conversation with Claude Code, before the agent was switched):"
        )
        XCTAssertEqual(
            deckQuoteHeading(mine, destination: DeckQuoteDestination(threadKey: "B", agentName: "Codex")),
            "Quoting my earlier message (from another conversation “fix-login” with Claude Code):"
        )
        var unnamed = earlier
        unnamed.agentName = ""
        XCTAssertEqual(
            deckQuoteHeading(DeckQuote(text: "x", author: "Claude Code", isExcerpt: true, source: unnamed),
                             destination: DeckQuoteDestination(threadKey: "A", agentName: "Codex")),
            "Quoting part of Claude Code's reply (from this conversation with the previous agent, before the agent was switched):"
        )
        XCTAssertEqual(
            deckQuoteHeading(reply, destination: DeckQuoteDestination(threadKey: "B", agentName: "Codex")),
            "Quoting Claude Code's reply (from another conversation “fix-login” with Claude Code):"
        )
        XCTAssertEqual(
            deckQuoteHeading(DeckQuote(text: "x", author: "Codex", isExcerpt: false, source: DeckQuoteSource(threadKey: "C")),
                             destination: DeckQuoteDestination(threadKey: "B", agentName: "Codex")),
            "Quoting Codex's reply (from another conversation):"
        )
        XCTAssertEqual(
            formatDeckPromptWithQuotes(text: "为什么？", quotes: [excerpt], destination: sameThread),
            "> Quoting part of Claude Code's reply:\n> x\n\n为什么？"
        )
    }

    // MARK: Fixtures

    private func claudeTabStore(_ server: MockLocalControlServer, capture: String = "> 你好\n● Read README.md\n准备就绪。") async throws -> DeckStore {
        server.seedSession(
            id: claudeSessionID,
            label: "Fugue",
            windows: [
                .init(id: "window:w-1", label: "fix-login", blockID: "block:b-1", programName: "claude", title: "Claude", cwd: "/tmp", statusState: "idle")
            ],
            captureText: capture
        )
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        store.carriedHistoryStoreURL = URL(fileURLWithPath: server.dir).appendingPathComponent("carried-history.json")
        await store.connectHost(id: DeckHostConfig.localMac.id)
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: claudeSessionID, windowID: "window:w-1")
        await store.refreshActiveBlockDetails()
        return store
    }

    private func installCodex(_ store: DeckStore, log: AppServerRequestLog, threads: [DeckAppServerThreadSummary] = []) {
        if let idx = store.appServerRuntimes.firstIndex(where: { $0.provider == .codex }) {
            store.appServerRuntimes[idx].isAvailable = true
            store.appServerRuntimes[idx].executablePath = "/usr/bin/false"
            store.appServerRuntimes[idx].isConnected = true
            store.appServerRuntimes[idx].threads = threads
        }
        store.appServerClients[.codex] = makeStubCodexClient(log: log)
    }

    private func sentTexts(_ server: MockLocalControlServer) -> [String] {
        server.recordedOps.filter { ($0["op"] as? String) == "send" }.compactMap { $0["text"] as? String }
    }

    private func turnTexts(_ log: AppServerRequestLog) -> [String] {
        log.all("turn/start").compactMap { (($0["input"] as? [[String: Any]])?.first?["text"]) as? String }
    }

    // MARK: Terminal agent (typed into the tab)

    func testATerminalAgentGetsTheQuoteTypedAheadOfThePrompt() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let store = try await claudeTabStore(server)
        defer { store.shutdownAllTransports() }
        let agent = store.activeThreadAgentName

        store.addQuote("准备就绪。", author: agent, isExcerpt: false, conversationAgent: agent)
        store.setDraftText("解释一下", for: store.activeComposerKey)
        store.sendComposerMessage()
        try await waitUntil { !self.sentTexts(server).isEmpty }

        XCTAssertEqual(sentTexts(server).first, "> Quoting \(agent)'s reply:\n> 准备就绪。\n\n解释一下")
        XCTAssertTrue(store.activeQuotes.isEmpty)
    }

    // MARK: Claude Code → Codex, and back to the Claude Code part afterwards

    func testAQuoteFromTheClaudePartReachesCodexAfterTheSwitch() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let store = try await claudeTabStore(server)
        defer { store.shutdownAllTransports() }
        let log = AppServerRequestLog()
        installCodex(store, log: log)
        let claude = store.activeThreadAgentName
        let claudeKey = try XCTUnwrap(store.activeThreadKey)

        // Quoted from the Claude Code conversation, sent with the switch to Codex.
        store.addQuote("准备就绪。", author: claude, isExcerpt: false, conversationAgent: claude)
        store.switchComposerAgent(to: .codex)
        XCTAssertNotNil(store.pendingAgentSwitch)
        store.setDraftText("继续", for: store.activeComposerKey)
        store.sendComposerMessage()
        try await waitUntil { !self.turnTexts(log).isEmpty }

        let quoteBlock = "> Quoting \(claude)'s reply (from this conversation with \(claude), before the agent was switched):\n> 准备就绪。\n\n继续"
        let first = try XCTUnwrap(turnTexts(log).first)
        XCTAssertTrue(first.hasPrefix("[Context handoff from \(claude)"), first)
        XCTAssertTrue(first.hasSuffix("[Current request]\n" + quoteBlock), first)

        // Now in the Codex thread, with the Claude Code conversation carried above it.
        let codexKey = try XCTUnwrap(store.activeThreadKey)
        XCTAssertNotEqual(codexKey, claudeKey)
        let carried = try XCTUnwrap(store.activeCarriedSegments.first)
        XCTAssertEqual(carried.agentName, claude)
        let carriedReply = try XCTUnwrap(carried.turns.last(where: { $0.kind == .assistant }))

        // What the conversation view does for 引用 on a carried row.
        store.addQuote(carriedReply.text, author: carried.agentName, isExcerpt: false, conversationAgent: carried.agentName, fromEarlierAgent: true)
        store.setDraftText("再看看", for: store.activeComposerKey)
        store.threadActivityByKey[codexKey] = .idle
        store.sendComposerMessage()
        try await waitUntil { self.turnTexts(log).count >= 2 }

        XCTAssertEqual(
            turnTexts(log).last,
            "> Quoting \(claude)'s reply (from this conversation with \(claude), before the agent was switched):\n> \(carriedReply.text)\n\n再看看"
        )
    }

    // MARK: Another thread's passage

    func testAQuoteTakenToAnotherThreadSaysWhichThreadItCameFrom() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let store = try await claudeTabStore(server)
        defer { store.shutdownAllTransports() }
        let log = AppServerRequestLog()
        let codexThread = DeckAppServerThreadSummary(provider: .codex, threadID: "th-b", name: "Codex B", cwd: "/tmp")
        installCodex(store, log: log, threads: [codexThread])
        let claude = store.activeThreadAgentName

        store.addQuote("准备就绪。", author: claude, isExcerpt: false, conversationAgent: claude)
        store.selectAppServerThread(provider: .codex, threadID: "th-b")
        XCTAssertTrue(store.activeQuotes.isEmpty, "the quote stays with the thread it was made in")
        XCTAssertEqual(store.quotesWaitingElsewhere.map(\.text), ["准备就绪。"])

        store.bringQuotesHere()
        XCTAssertEqual(store.activeQuotes.map(\.text), ["准备就绪。"])
        XCTAssertTrue(store.quotesWaitingElsewhere.isEmpty)

        store.setDraftText("这和你的结论一致吗？", for: store.activeComposerKey)
        store.sendComposerMessage()
        try await waitUntil { !self.turnTexts(log).isEmpty }

        XCTAssertEqual(
            turnTexts(log).first,
            "> Quoting \(claude)'s reply (from another conversation “fix-login” with \(claude)):\n> 准备就绪。\n\n这和你的结论一致吗？"
        )
    }
}

/// Permission modes: what each agent runs with, read back from it, switched where it can be.
@MainActor
final class DeckPermissionModeTests: XCTestCase {
    /// Status lines as Claude Code 2.1.337 draws them (captured from a real session).
    nonisolated static let claudeScreens: [DeckClaudePermissionMode: String] = [
        .bypassPermissions: "❯ \n────\n  🤖 Opus 5.5 | 🧠 high | 📁 Fugue\n  ⏵⏵ bypass permissions on (shift+tab to cycle) · ← 2 agents",
        .auto: "❯ \n────\n  ⏵⏵ auto mode on (shift+tab to cycle) · ← 2 agents",
        .manual: "❯ Try \"create a util logging.py that…\"\n────\n  🤖 Opus 5.5\n  ⏸ manual mode on · ← 2 agents",
        .acceptEdits: "❯ \n────\n  ⏵⏵ accept edits on (shift+tab to cycle) · ← 2 agents",
        .plan: "❯ \n────\n  ⏸ plan mode on (shift+tab to cycle) · ← 2 agents\n  ∷ Session was started with bypass permissions, so plan mode won't ask before most edits or commands."
    ]

    nonisolated static let claudePermissionDialog = """
      Writing deck-probe to probe.txt
      ⎿  $ echo deck-probe > probe.txt
    ────────────────────────────────────────────────────────────
     Bash command
     Write deck-probe to probe.txt
    ╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌
     echo deck-probe > probe.txt
    ╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌
     Do you want to proceed?
     ❯ 1. Yes
       2. Yes, and always allow access to /tmp/cwd from this project
       3. Yes, and switch to auto mode · auto mode handles these prompts for you
       4. No
     Esc to cancel · Tab to amend · ctrl+x r to report unwanted prompt
    """

    func testClaudesStatusLineTellsTheMode() {
        for (mode, screen) in Self.claudeScreens {
            XCTAssertEqual(DeckClaudePermissionMode.current(onScreen: screen), mode, screen)
        }
        XCTAssertEqual(DeckClaudePermissionMode.current(onScreen: "❯ \n────\n  ? for shortcuts"), .manual, "older versions show nothing in their default mode")
        XCTAssertNil(DeckClaudePermissionMode.current(onScreen: Self.claudePermissionDialog), "a dialog covers the status line")
        XCTAssertNil(DeckClaudePermissionMode.current(onScreen: "$ ls\nREADME.md"))
    }

    /// A simulated Claude Code: Shift+Tab moves through `cycle`; `dialogAfter` presses, a dialog covers the status line.
    private final class FakeClaude: @unchecked Sendable {
        var cycle: [DeckClaudePermissionMode]
        var index = 0
        var presses = 0
        var dialogAfter: Int?
        init(_ cycle: [DeckClaudePermissionMode], at start: DeckClaudePermissionMode, dialogAfter: Int? = nil) {
            self.cycle = cycle
            self.index = cycle.firstIndex(of: start) ?? 0
            self.dialogAfter = dialogAfter
        }
        func press() { presses += 1; index = (index + 1) % cycle.count }
        var screen: String {
            if let dialogAfter, presses >= dialogAfter { return DeckPermissionModeTests.claudePermissionDialog }
            return DeckPermissionModeTests.claudeScreens[cycle[index]] ?? ""
        }
    }

    private func run(_ fake: FakeClaude, to target: DeckClaudePermissionMode) async throws -> DeckClaudePermissionMode {
        try await DeckClaudePermissionMode.switchMode(
            to: target,
            pressShiftTab: { fake.press() },
            screen: { fake.screen },
            pause: {}
        )
    }

    func testShiftTabIsPressedUntilTheStatusLineShowsTheMode() async throws {
        let withBypass: [DeckClaudePermissionMode] = [.bypassPermissions, .auto, .manual, .acceptEdits, .plan]
        let fake = FakeClaude(withBypass, at: .bypassPermissions)
        let reached = try await run(fake, to: .plan)
        XCTAssertEqual(reached, .plan)
        XCTAssertEqual(fake.presses, 4)

        let again = FakeClaude(withBypass, at: .plan)
        _ = try await run(again, to: .bypassPermissions)
        XCTAssertEqual(again.presses, 1, "the cycle wraps")

        let already = FakeClaude(withBypass, at: .auto)
        _ = try await run(already, to: .auto)
        XCTAssertEqual(already.presses, 0)
    }

    func testAModeOutsideTheCycleIsReportedAndTheModeIsLeftAsItWas() async throws {
        // Started without bypass allowed: Bypass is not in the cycle.
        let fake = FakeClaude([.auto, .manual, .acceptEdits, .plan], at: .auto)
        do {
            _ = try await run(fake, to: .bypassPermissions)
            XCTFail("bypass is not offered")
        } catch let failure as DeckClaudePermissionMode.SwitchFailure {
            XCTAssertEqual(failure, .notOffered(.bypassPermissions))
        }
        XCTAssertEqual(fake.presses, 4)
        XCTAssertEqual(fake.cycle[fake.index], .auto, "back where it was")
    }

    func testNothingIsPressedIntoADialog() async throws {
        let covered = FakeClaude([.bypassPermissions, .auto], at: .bypassPermissions, dialogAfter: 0)
        do {
            _ = try await run(covered, to: .auto)
            XCTFail("the mode cannot be read")
        } catch let failure as DeckClaudePermissionMode.SwitchFailure {
            XCTAssertEqual(failure, .unreadable)
        }
        XCTAssertEqual(covered.presses, 0)

        // A dialog comes up half way: no more keys.
        let midway = FakeClaude([.bypassPermissions, .auto, .manual, .acceptEdits, .plan], at: .bypassPermissions, dialogAfter: 2)
        do {
            _ = try await run(midway, to: .plan)
            XCTFail("a dialog came up")
        } catch {}
        XCTAssertEqual(midway.presses, 2)
    }

    func testLaunchFlags() {
        XCTAssertEqual(DeckClaudePermissionMode.bypassPermissions.launchArguments, ["--dangerously-skip-permissions"])
        XCTAssertEqual(DeckClaudePermissionMode.plan.launchArguments, ["--allow-dangerously-skip-permissions", "--permission-mode", "plan"])
        XCTAssertEqual(DeckClaudePermissionMode.manual.launchArguments, ["--allow-dangerously-skip-permissions", "--permission-mode", "manual"])
        XCTAssertEqual(DeckLaunchPermissions.arguments(for: .codex, claudeMode: .plan), ["--dangerously-bypass-approvals-and-sandbox"])
        XCTAssertEqual(DeckLaunchPermissions.arguments(for: .trae, claudeMode: .plan), ["--permission-mode", "bypass_permissions"])
        XCTAssertEqual(DeckLaunchPermissions.arguments(for: .agy, claudeMode: .plan), ["--dangerously-skip-permissions"])
        XCTAssertEqual(DeckLaunchPermissions.arguments(for: .cursor, claudeMode: .plan), ["--yolo"])

        let store = DeckStore(autoStart: false)
        UserDefaults.standard.removeObject(forKey: store.claudeLaunchPermissionModeKey)
        let fresh = DeckStore(autoStart: false)
        XCTAssertEqual(fresh.claudeLaunchPermissionMode, .bypassPermissions, "the user's Claude sessions run with --dangerously-skip-permissions")
        XCTAssertEqual(fresh.launchPermissionArguments(for: .claude), ["--dangerously-skip-permissions"])

        XCTAssertEqual(DeckPermissionControl.control(for: .codex, viaAppServer: true), .appServerPerTurn)
        XCTAssertEqual(DeckPermissionControl.control(for: .codex, viaAppServer: false), .launchBypassOnly(flags: ["--dangerously-bypass-approvals-and-sandbox"]))
        XCTAssertEqual(DeckPermissionControl.control(for: .claude, viaAppServer: false), .claudeShiftTab)
    }

    /// A Claude Code started from Deck is launched with the mode's flags.
    func testAClaudeStartedFromDeckGetsTheLaunchModesFlags() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        server.seedSession(id: "session:dddddddd-dddd-dddd-dddd-dddddddddddd", label: "Deck", windows: [
            .init(id: "window:z", label: "zsh", blockID: "block:z", programName: "zsh", title: "zsh", cwd: "/tmp", statusState: nil)
        ])
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { store.shutdownAllTransports() }
        await store.connectHost(id: DeckHostConfig.localMac.id)
        store.setClaudeLaunchPermissionMode(.plan)
        defer { UserDefaults.standard.removeObject(forKey: store.claudeLaunchPermissionModeKey) }

        await store.createThread(hostID: DeckHostConfig.localMac.id, agent: .claude, sessionLabel: "t", cwd: "/tmp",
                                 inExistingSessionID: "session:dddddddd-dddd-dddd-dddd-dddddddddddd")
        let new = try XCTUnwrap(server.recordedOps.first(where: { ($0["op"] as? String) == "new" }))
        let script = try XCTUnwrap((new["command"] as? [String])?.last)
        XCTAssertTrue(script.contains("'claude' '--allow-dangerously-skip-permissions' '--permission-mode' 'plan'"), script)
    }

    /// Switching from the composer in a Claude Code tab: Shift+Tab goes in until the screen shows the mode.
    func testSwitchingAClaudeTabPressesShiftTabUntilTheScreenShowsTheMode() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let order: [DeckClaudePermissionMode] = [.bypassPermissions, .auto, .manual, .acceptEdits, .plan]
        server.seedSession(id: "session:cccccccc-cccc-cccc-cccc-cccccccccccc", label: "Fugue", windows: [
            .init(id: "window:c", label: "c", blockID: "block:c", programName: "claude", title: "Claude", cwd: "/tmp", statusState: "idle")
        ], captureText: Self.claudeScreens[.bypassPermissions]!)
        var index = 0
        server.onSend = { block, text in
            guard text == "\u{1b}[Z" else { return }
            index = (index + 1) % order.count
            server.setCaptureTextLocked(blockID: block, text: Self.claudeScreens[order[index]]!)
        }
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { store.shutdownAllTransports() }
        await store.connectHost(id: DeckHostConfig.localMac.id)
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: "session:cccccccc-cccc-cccc-cccc-cccccccccccc", windowID: "window:c")
        await store.refreshActiveBlockDetails()
        XCTAssertEqual(store.composerPermissionControl, .claudeShiftTab)
        XCTAssertEqual(store.activeClaudePermissionMode, .bypassPermissions, "read from the tab's status line")

        store.switchClaudePermissionMode(to: .acceptEdits)
        XCTAssertTrue(store.isSwitchingActivePermissionMode)
        try await waitUntil(10) { !store.isSwitchingActivePermissionMode }

        let keys = server.recordedOps.filter { ($0["op"] as? String) == "send" }.compactMap { $0["text"] as? String }
        XCTAssertEqual(keys, Array(repeating: "\u{1b}[Z", count: 3))
        XCTAssertEqual(store.activeClaudePermissionMode, .acceptEdits)
    }

    // MARK: Codex / TRAE app-server

    func testTheServersPermissionsAreReadBack() {
        let resume = DeckAppServerPermissions(from: ["approvalPolicy": "never", "sandbox": ["type": "dangerFullAccess"]])
        XCTAssertEqual(resume?.accessMode, .fullAccess)
        let settings = DeckAppServerPermissions(from: ["threadId": "t", "threadSettings": ["approvalPolicy": "on-request", "sandboxPolicy": ["type": "readOnly", "networkAccess": false]]])
        XCTAssertEqual(settings?.accessMode, .readOnly)
        let legacy = DeckAppServerPermissions(from: ["approvalPolicy": "on-request", "sandbox": "workspace-write"])
        XCTAssertEqual(legacy?.accessMode, .workspaceWrite)
        let custom = DeckAppServerPermissions(from: ["approvalPolicy": "untrusted", "sandbox": ["type": "workspaceWrite"]])
        XCTAssertNotNil(custom)
        XCTAssertNil(custom?.accessMode, "not one of Deck's modes")
        XCTAssertNil(DeckAppServerPermissions(from: ["threadId": "t"]))
    }

    /// A Codex thread keeps its own mode until one is picked in Deck; the pick goes with the next turn.
    func testACodexTurnCarriesTheModeOnlyOnceItIsPicked() async throws {
        let store = DeckStore(autoStart: false)
        defer { store.shutdownAllTransports() }
        let log = AppServerRequestLog()
        if let idx = store.appServerRuntimes.firstIndex(where: { $0.provider == .codex }) {
            store.appServerRuntimes[idx].isAvailable = true
            store.appServerRuntimes[idx].isConnected = true
            store.appServerRuntimes[idx].threads = [DeckAppServerThreadSummary(provider: .codex, threadID: "th-1", cwd: "/tmp")]
        }
        let client = makeStubCodexClient(log: log, resumePermissions: ["approvalPolicy": "never", "sandbox": ["type": "dangerFullAccess"]])
        store.appServerClients[.codex] = client
        client.onThreadPermissions = { threadID, permissions in
            Task { @MainActor in
                store.appServerPermissionsByThread[DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: threadID)] = permissions
            }
        }

        store.selectAppServerThread(provider: .codex, threadID: "th-1")
        XCTAssertEqual(store.composerPermissionControl, .appServerPerTurn)
        try await waitUntil { store.activeAppServerPermissions != nil }
        let resume = try XCTUnwrap(log.all("thread/resume").first)
        XCTAssertNil(resume["approvalPolicy"], "opening a thread does not change its mode")
        XCTAssertEqual(store.activeAppServerPermissions?.accessMode, .fullAccess, "read back from the server")
        XCTAssertEqual(store.activeAccessMode, .fullAccess)

        store.setDraftText("一", for: store.activeComposerKey)
        store.sendComposerMessage()
        try await waitUntil { log.all("turn/start").count == 1 }
        XCTAssertNil(log.all("turn/start")[0]["approvalPolicy"], "nothing picked: the thread keeps its mode")

        store.selectComposerAccessMode(.workspaceWrite)
        store.threadActivityByKey[store.activeThreadKey!] = .idle
        store.setDraftText("二", for: store.activeComposerKey)
        store.sendComposerMessage()
        try await waitUntil { log.all("turn/start").count == 2 }
        let second = log.all("turn/start")[1]
        XCTAssertEqual(second["approvalPolicy"] as? String, "on-request")
        XCTAssertEqual((second["sandboxPolicy"] as? [String: Any])?["type"] as? String, "workspaceWrite")

        // The server confirms what is in effect.
        store.handleAppServerNotification(provider: .codex, method: "thread/settings/updated", params: [
            "threadId": "th-1",
            "threadSettings": ["approvalPolicy": "on-request", "sandboxPolicy": ["type": "workspaceWrite"]]
        ])
        XCTAssertEqual(store.activeAppServerPermissions?.accessMode, .workspaceWrite)
    }

    func testAPermissionRequestIsAnsweredWithWhatItAskedFor() {
        let request = DeckAppServerClient.parseApprovalRequest(
            id: .int(7),
            method: "item/permissions/requestApproval",
            params: [
                "threadId": "t", "turnId": "u", "itemId": "i", "cwd": "/tmp", "startedAtMs": 0,
                "reason": "需要写入构建目录",
                "permissions": ["fileSystem": ["write": ["/opt/build"]], "network": ["enabled": true]]
            ],
            provider: .codex
        )
        let req = try? XCTUnwrap(request)
        XCTAssertEqual(req?.headline, "请求沙箱之外的权限")
        XCTAssertEqual(req?.detailText, "写入 /opt/build；访问网络")
        XCTAssertEqual(req?.reasonText, "需要写入构建目录")
        let accept = req?.responseResult(decision: "accept")
        XCTAssertEqual(accept?["scope"] as? String, "turn")
        XCTAssertEqual(((accept?["permissions"] as? [String: Any])?["fileSystem"] as? [String: Any])?["write"] as? [String], ["/opt/build"])
        XCTAssertEqual(req?.responseResult(decision: "acceptForSession")["scope"] as? String, "session")
        XCTAssertEqual((req?.responseResult(decision: "decline")["permissions"] as? [String: Any])?.isEmpty, true)

        let command = DeckAppServerClient.parseApprovalRequest(
            id: .int(8), method: "item/commandExecution/requestApproval",
            params: ["threadId": "t", "turnId": "u", "itemId": "i", "command": "ls"], provider: .codex
        )
        XCTAssertEqual(command?.responseResult(decision: "accept")["decision"] as? String, "accept")
    }

    /// Claude Code's permission dialog becomes a card with its own choices, each picked by number.
    func testClaudesPermissionDialogBecomesACardWithItsChoices() throws {
        let prompt = try XCTUnwrap(DeckTranscriptFallback.detectApproval(Self.claudePermissionDialog))
        XCTAssertEqual(prompt.message, "Bash command\nWrite deck-probe to probe.txt\necho deck-probe > probe.txt\nDo you want to proceed?")
        XCTAssertEqual(prompt.choices.map(\.sequence), ["1", "2", "3", "4"])
        XCTAssertEqual(prompt.choices.first?.label, "1. Yes")
        XCTAssertEqual(prompt.choices.first?.is_primary, true)
        XCTAssertEqual(prompt.choices.last?.label, "4. No")
        XCTAssertEqual(prompt.choices.last?.is_danger, true)
        // Other confirmations keep the generic card.
        XCTAssertEqual(DeckTranscriptFallback.detectApproval("Do you trust the files in this folder?\nEnter to confirm")?.choices.count, 3)
    }
}
