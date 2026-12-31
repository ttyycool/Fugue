import Foundation
import XCTest
@testable import FugueDeck

/// An Antigravity (agy) tab's model, reasoning level and context (user reports 2026-12-20 and
/// 2026-12-21: the terminal said XHigh, Fugue Agents said Low and 0%; then a new HUD changed the
/// status line's layout under a reader of its text): the chip shows what agy hands its
/// `statusLine` command, as the server reads it (`agent.status`), else the model its log's latest
/// answer names, never the status line's text; a pick is typed into agy as `/model <id>` and
/// `/effort <level>` once it is idle.
@MainActor
final class DeckAntigravityModelTests: XCTestCase {
    private let sessionID = "session:aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
    private var savedConfirmReads: [TimeInterval] = []

    override func setUp() async throws {
        savedConfirmReads = DeckStore.terminalSettingsConfirmReads
        DeckStore.terminalSettingsConfirmReads = [0.15, 0.15]
    }

    override func tearDown() async throws {
        DeckStore.terminalSettingsConfirmReads = savedConfirmReads
    }

    /// agy's list as `agy models` gives it, grouped by effort (`parse_antigravity`): titles with
    /// and without a version number.
    private let agyCatalog = [
        DeckAppServerModel(id: "gemini-9-stub", model: "gemini-9-stub", displayName: "Gemini Stub",
                           supportedEfforts: ["low", "medium", "high", "xhigh"].map { DeckReasoningEffortOption(effort: $0) },
                           defaultEffort: "low", isDefault: true),
        DeckAppServerModel(id: "gemini-9-other", model: "gemini-9-other", displayName: "Gemini 9 Other",
                           supportedEfforts: ["low", "medium", "high"].map { DeckReasoningEffortOption(effort: $0) },
                           defaultEffort: "low"),
        DeckAppServerModel(id: "gemini-pro-orchestrator", model: "gemini-pro-orchestrator", displayName: "Orchestrator (Stub)"),
    ]

    /// What agy reports through its status line payload, as the server answers `agent.status`.
    private func report(_ server: MockLocalControlServer, model: String?, effort: String?, source: String = "statusline",
                        context: [String: Any]? = ["used": 419_000, "window": 1_000_000, "percent": 42.0]) {
        var reply: [String: Any] = ["agent": "agy", "source": source]
        if let model { reply["model"] = model }
        if let effort { reply["effort"] = effort }
        if let context { reply["context"] = context }
        server.setForwardedReply("agent.status", reply)
    }

    /// A user's HUD under agy's input box: it names no model, and its text is never read.
    private let hud = "◆ some HUD | 📁 repo | ctx ?"

    /// The bottom of agy's screen as `capture` gives it: its input box (`>` between two rules), a
    /// running command, and `status` under them.
    private func agyScreen(status: String, typed: String = "") -> String {
        let rule = String(repeating: "─", count: 60)
        return """
          The build passes now.

        \(rule)
        >\(typed.isEmpty ? "" : " " + typed)
        \(rule)
          ● [10:00:00] swift build running
        \(rule)
        \(status)
        """
    }

    // MARK: - Names and levels

    func testAgysModelTitleFindsItsEntryInTheList() {
        XCTAssertEqual(DeckRunningModel.antigravityCatalogEntry(named: "Gemini Stub", in: agyCatalog)?.id, "gemini-9-stub")
        XCTAssertEqual(DeckRunningModel.antigravityCatalogEntry(named: "Gemini 9 Stub", in: agyCatalog)?.id, "gemini-9-stub",
                       "a version number the list leaves out")
        XCTAssertEqual(DeckRunningModel.antigravityCatalogEntry(named: "Gemini Other", in: agyCatalog)?.id, "gemini-9-other",
                       "one agy's title leaves out")
        XCTAssertEqual(DeckRunningModel.antigravityCatalogEntry(named: "Orchestrator (Stub)", in: agyCatalog)?.id, "gemini-pro-orchestrator")
        XCTAssertEqual(DeckRunningModel.antigravityCatalogEntry(named: "gemini-9-stub", in: agyCatalog)?.id, "gemini-9-stub")
        XCTAssertNil(DeckRunningModel.antigravityCatalogEntry(named: "Some New Model", in: agyCatalog))
        XCTAssertEqual(DeckRunningModel.antigravityEffortID("XHigh"), "xhigh")
        XCTAssertNil(DeckRunningModel.antigravityEffortID("Stub"))
        XCTAssertEqual(DeckRunningModel.antigravitySplitModelEffort("gemini-9-stub-xhigh")?.model, "gemini-9-stub")
        XCTAssertNil(DeckRunningModel.antigravitySplitModelEffort("gemini-pro-orchestrator"))
    }

    func testAgysLogTurnsCarryTheirModelAndEffort() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agy-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("transcript_full.jsonl")
        try [
            #"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>\nhi\n</USER_REQUEST>"}"#,
            #"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","model":"gemini-9-stub-low","content":"hello"}"#,
            #"{"step_index":2,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>\nagain\n</USER_REQUEST>"}"#,
            #"{"step_index":3,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","model":"gemini-9-stub-xhigh","content":"once more"}"#,
            #"{"step_index":4,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","model":"gemini-pro-orchestrator","content":"planned"}"#,
        ].joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        let turns = try XCTUnwrap(DeckLocalTrackAReader.parseAntigravityTranscript(at: url)).filter { $0.kind == .assistant }
        XCTAssertEqual(turns.map(\.model), ["gemini-9-stub", "gemini-pro-orchestrator"])
        XCTAssertEqual(turns.map(\.effort), ["low", nil])
    }

    // MARK: - The chip

    /// A local agy tab of the mock socket, its screen `capture`, idle; with `terminal`, Deck's
    /// keys reach it.
    private func tab(_ server: MockLocalControlServer, capture: String, terminal: FakeAgentTerminal? = nil) async throws -> (DeckStore, String) {
        server.setListedFeatures(MockLocalControlServer.serverFeatures + [DeckServerFeatureName.agentStatus])
        server.seedSession(
            id: sessionID, label: "repo",
            windows: [.init(id: "window:w-1", label: "w", blockID: "block:b-1", programName: "agy",
                            title: "Antigravity", cwd: "/tmp", statusState: "idle")],
            captureText: capture
        )
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        store.discoveredModelsByAgent[.agy] = agyCatalog
        await store.connectHost(id: DeckHostConfig.localMac.id)
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: sessionID, windowID: "window:w-1")
        await store.refreshActiveBlockDetails()
        let key = try XCTUnwrap(store.activeThreadKey)
        store.threadActivityByKey[key] = .idle
        if var transcript = store.activeTranscript {
            transcript.activity = .idle
            store.activeTranscript = transcript
        }
        if let terminal {
            terminal.attach(server, socket: server.socketPath)
            let port = terminal.port
            store.terminalInputPortOverride = { _ in port }
        }
        return (store, key)
    }

    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        XCTAssertTrue(condition(), "timed out")
    }

    func testAnAgyTabsChipShowsWhatAgyReports() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        report(server, model: "Gemini Stub", effort: "xhigh")
        let (store, key) = try await tab(server, capture: agyScreen(status: hud))
        defer { store.shutdownAllTransports() }
        XCTAssertEqual(store.currentThreadAgentPreset, .agy)
        XCTAssertEqual(store.effectiveComposerSelectedModelID, "gemini-9-stub")
        XCTAssertEqual(store.effectiveComposerCatalogModel?.id, "gemini-9-stub", "the entry the picker marks")
        XCTAssertEqual(store.effectiveComposerEffort, "xhigh", "not the list's default, Low")
        XCTAssertEqual(store.composerModelSwitch, .typedIntoTerminal)
        XCTAssertNil(store.composerModelSwitchUnavailableReason)
        // agy's own share of its context, not tokens over a guessed window.
        XCTAssertEqual(try XCTUnwrap(store.tokenUsageByThread[key]?.fractionUsed), 0.42, accuracy: 0.001)

        // `/model` and `/effort` typed in the terminal: agy reports them.
        report(server, model: "Gemini 9 Other", effort: "medium")
        await store.refreshActiveBlockDetails()
        XCTAssertEqual(store.effectiveComposerSelectedModelID, "gemini-9-other")
        XCTAssertEqual(store.effectiveComposerEffort, "medium")

        // A status line that names another model is the user's HUD: not read.
        server.setCaptureText(blockID: "block:b-1", text: agyScreen(status: "🤖 Gemini Stub (Low) | 📁 repo"))
        await store.refreshActiveBlockDetails()
        XCTAssertEqual(store.effectiveComposerSelectedModelID, "gemini-9-other")
        XCTAssertEqual(store.effectiveComposerEffort, "medium")

        // Without agy's report the model is the log's (none here): nothing read off the screen.
        report(server, model: "gemini-9-stub", effort: "low", source: "transcript", context: ["used": 358_500])
        await store.refreshActiveBlockDetails()
        XCTAssertNil(store.activeTerminalAntigravityStatus)
        XCTAssertEqual(store.tokenUsageByThread[key]?.usedTokens, 358_500)
    }

    func testAgysContextFromItsLogCountsTheCache() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agy-ctx-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("transcript_full.jsonl")
        try #"{"step_index":3,"source":"MODEL","type":"PLANNER_RESPONSE","model":"gemini-9-stub-xhigh","input_tokens":3500,"cache_read_tokens":355000,"output_tokens":275}"#
            .write(to: url, atomically: true, encoding: .utf8)
        let usage = try XCTUnwrap(DeckLocalTrackAReader.antigravityContextUsage(at: url))
        XCTAssertEqual(usage.usedTokens, 358_500, "input and cache, where input and output said 3.8k")
    }

    // MARK: - Switching

    func testAgysCommands() {
        XCTAssertEqual(DeckPendingTerminalSettings(model: "gemini-9-other", effort: "high").commands(for: .agy),
                       ["/model gemini-9-other\r", "/effort high\r"], "the model, then its level")
        XCTAssertEqual(DeckPendingTerminalSettings(effort: "xhigh").commands(for: .agy), ["/effort xhigh\r"])
        XCTAssertEqual(DeckPendingTerminalSettings(model: "gemini-pro-orchestrator").commands(for: .agy), ["/model gemini-pro-orchestrator\r"])
        // agy runs the words after `/model <name>` as a prompt: never a name of more than one word.
        XCTAssertEqual(DeckPendingTerminalSettings(model: "Gemini Stub", effort: "low").commands(for: .agy), ["/effort low\r"])
        XCTAssertEqual(DeckPendingTerminalSettings(model: "default").commands(for: .agy), [])
    }

    func testAnIdleAgyTabTakesAnEffortAndAModel() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let terminal = FakeAgentTerminal()
        report(server, model: "Gemini Stub", effort: "xhigh")
        let (store, key) = try await tab(server, capture: agyScreen(status: hud), terminal: terminal)
        defer { store.shutdownAllTransports() }

        store.selectComposerEffort("high")
        XCTAssertEqual(store.effectiveComposerEffort, "high", "the chip shows the pick before agy reports it")
        try await waitUntil { !terminal.submitted.isEmpty }
        XCTAssertEqual(terminal.submitted, ["/effort high"])
        // agy reports it: that is what the chip reads again, and nothing is told.
        report(server, model: "Gemini Stub", effort: "high")
        try await waitUntil { store.terminalSettingsAwaitingByThread[key] == nil }
        XCTAssertEqual(store.effectiveComposerEffort, "high")
        XCTAssertNil(store.toastMessage)

        // Another model keeps the level it runs when the model has it: `/model`, then `/effort`.
        store.selectComposerModel("gemini-9-other")
        XCTAssertEqual(store.effectiveComposerSelectedModelID, "gemini-9-other")
        try await waitUntil { terminal.submitted.count == 3 }
        XCTAssertEqual(terminal.submitted, ["/effort high", "/model gemini-9-other", "/effort high"])
        report(server, model: "Gemini 9 Other", effort: "high")
        try await waitUntil { store.terminalSettingsAwaitingByThread[key] == nil }
        XCTAssertNil(store.toastMessage)
        XCTAssertEqual(store.effectiveComposerSelectedModelID, "gemini-9-other")
    }

    func testAnAgySwitchItDidNotTakeIsTold() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let terminal = FakeAgentTerminal()
        report(server, model: "Gemini Stub", effort: "xhigh")
        let (store, key) = try await tab(server, capture: agyScreen(status: hud), terminal: terminal)
        defer { store.shutdownAllTransports() }

        store.selectComposerEffort("low")
        try await waitUntil { !terminal.submitted.isEmpty }
        // agy's report never changes.
        try await waitUntil { store.terminalSettingsAwaitingByThread[key] == nil }
        XCTAssertEqual(store.effectiveComposerEffort, "xhigh", "the chip shows what agy runs again")
        XCTAssertEqual(store.toastMessage, "Antigravity 没有切换过去，仍在用 gemini-9-stub xhigh")
    }

    /// Without agy's report the log names a new model only once agy answers: a switch is not told
    /// as failed then.
    func testASwitchIsNotToldAsFailedWithoutAgysReport() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let terminal = FakeAgentTerminal()
        report(server, model: "gemini-9-stub", effort: "xhigh", source: "transcript", context: nil)
        let (store, key) = try await tab(server, capture: agyScreen(status: hud), terminal: terminal)
        defer { store.shutdownAllTransports() }

        store.selectComposerEffort("low")
        try await waitUntil { !terminal.submitted.isEmpty }
        try await waitUntil { store.terminalSettingsAwaitingByThread[key] == nil }
        XCTAssertNil(store.toastMessage)
    }

    func testABusyAgyTabTakesTheSwitchOnceIdle() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let terminal = FakeAgentTerminal()
        report(server, model: "Gemini Stub", effort: "xhigh")
        let (store, key) = try await tab(server, capture: agyScreen(status: hud), terminal: terminal)
        defer { store.shutdownAllTransports() }
        store.threadActivityByKey[key] = .working

        store.selectComposerEffort("medium")
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertTrue(terminal.submitted.isEmpty, "nothing typed into a running turn")
        XCTAssertTrue(store.composerModelSwitchIsPending)
        store.threadActivityByKey[key] = .idle
        store.requestTerminalSettingsApply()
        try await waitUntil { !terminal.submitted.isEmpty }
        XCTAssertEqual(terminal.submitted, ["/effort medium"])
    }

    // MARK: - agy's input box

    /// agy's box as fugue-server's `vt` format gives it: `>` in a colour between two grey rules,
    /// the cursor after it.
    private func agyVT(typed: String, cursorColumn: Int) -> String {
        let rule = "\u{1B}[0m\u{1B}[38;5;8m" + String(repeating: "─", count: 60) + "\u{1B}[0m"
        return [
            "  The build passes now.",
            rule,
            "\u{1B}[0m\u{1B}[38;5;12m>\u{1B}[0m" + (typed.isEmpty ? "" : " " + typed),
            rule,
            "\u{1B}[0m\u{1B}[38;5;14m🤖\u{1B}[0m \u{1B}[0m\u{1B}[38;5;14mGemini Stub (XHigh)\u{1B}[0m",
        ].joined(separator: "\r\n") + "\u{1B}[3;\(cursorColumn)H"
    }

    func testAgysInputBoxIsReadForASwitch() {
        let empty = DeckTerminalInputBox.parse(vt: agyVT(typed: "", cursorColumn: 3), antigravity: true)
        XCTAssertEqual(empty?.text, "")
        let typed = DeckTerminalInputBox.parse(vt: agyVT(typed: "/model gemini-9-other", cursorColumn: 24), antigravity: true)
        XCTAssertEqual(typed?.text, "/model gemini-9-other")
        XCTAssertEqual(typed?.cursorAtEnd, true)
        // Read only for a switch: Deck's other readers of the box leave agy's alone, as before.
        XCTAssertNil(DeckTerminalInputBox.parse(vt: agyVT(typed: "", cursorColumn: 3)))
        XCTAssertFalse(DeckStore.readsTerminalInput(source: "track_a_antigravity", programName: "agy", agentName: "Antigravity"))
    }
}
