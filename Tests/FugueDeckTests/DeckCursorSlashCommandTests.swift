import XCTest
@testable import FugueDeck

/// A `/command` sent from Deck to a Cursor terminal tab. Cursor's input opens its command list on
/// `/`, and Enter takes the entry the list highlights: for a name it does not list that is another
/// command (`/zen` ran `/humanizer` in Cursor 2026.12.04), and on a skill Enter only attaches it.
/// A space after the name closes the list, so Deck types `/name `, then Enter.
@MainActor
final class DeckCursorSlashCommandTests: XCTestCase {
    private let sessionID = "session:cccccccc-cccc-cccc-cccc-cccccccccccc"
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("deck-cursor-slash-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    func testALoneCommandGoesWithASpaceOnlyToAgentsWhoseListEnterPicksFrom() {
        XCTAssertEqual(DeckPromptDelivery.commandSequence("/summarize", cli: .cursor), "/summarize \r")
        XCTAssertEqual(DeckPromptDelivery.commandSequence("  /probe-skill \n", cli: .cursor), "/probe-skill \r")
        XCTAssertEqual(DeckPromptDelivery.commandSequence("/clear", cli: .agy), "/clear \r")
        XCTAssertNil(DeckPromptDelivery.commandSequence("/plan fix the build", cli: .cursor),
                     "the space before the argument already closes the list")
        XCTAssertNil(DeckPromptDelivery.commandSequence("/plan\nsecond line", cli: .cursor))
        XCTAssertNil(DeckPromptDelivery.commandSequence("look at this", cli: .cursor))
        XCTAssertNil(DeckPromptDelivery.commandSequence("/", cli: .cursor))
        for cli in [DeckComposerCLI.claude, .codex, .trae] {
            XCTAssertNil(DeckPromptDelivery.commandSequence("/new", cli: cli), "\(cli): typed as before")
        }
    }

    /// A local tab running `program` on a mock Fugue socket, idle, its input going to `terminal`.
    private func tab(_ server: MockLocalControlServer, program: String, title: String,
                     terminal: FakeAgentTerminal) async throws -> (DeckStore, String) {
        server.seedSession(
            id: sessionID, label: "repo",
            windows: [.init(id: "window:w-1", label: "w", blockID: "block:b-1", programName: program,
                            title: title, cwd: scratch.path, statusState: "idle")]
        )
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        await store.connectHost(id: DeckHostConfig.localMac.id)
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: sessionID, windowID: "window:w-1")
        await store.refreshActiveBlockDetails()
        let key = try XCTUnwrap(store.activeThreadKey)
        store.threadActivityByKey[key] = .idle
        // The tab is on this Mac's (mock) server; its input reaches the fake terminal behind the mock.
        terminal.attach(server, socket: server.socketPath)
        return (store, key)
    }

    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        XCTAssertTrue(condition(), "timed out")
    }

    private func send(_ text: String, from store: DeckStore) {
        store.setDraftText(text, for: store.activeComposerKey)
        store.sendComposerMessage()
    }

    /// Cursor's CLI titles its tab "Grok Build · <folder>" and runs as `cursor-agent` or `agent`:
    /// the tab is Cursor's by its process, whatever the title says.
    func testAGrokBuildTitledCursorTabIsCursors() async throws {
        for program in ["cursor-agent", "agent"] {
            let server = try MockLocalControlServer()
            defer { server.stop() }
            let (store, _) = try await tab(server, program: program, title: "Grok Build · Fugue", terminal: FakeAgentTerminal())
            defer { store.shutdownAllTransports() }
            XCTAssertEqual(store.activeThreadAgentName, "Cursor", program)
            XCTAssertEqual(store.currentThreadAgentPreset, .cursor, program)
            XCTAssertEqual(store.composerCLI, .cursor, program)
            XCTAssertTrue(store.composerCommands.contains { $0.name == "summarize" }, program)
        }
    }

    func testACursorTabListsCursorsCommandsAndTypesThemSoItsListCannotPickAnother() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let terminal = FakeAgentTerminal()
        let (store, key) = try await tab(server, program: "cursor-agent", title: "Cursor Agent", terminal: terminal)
        defer { store.shutdownAllTransports() }
        XCTAssertEqual(store.activeThreadAgentName, "Cursor")
        XCTAssertEqual(store.composerCLI, .cursor)
        XCTAssertTrue(store.composerCommands.contains { $0.name == "summarize" })
        XCTAssertFalse(store.composerCommands.contains { $0.name == "compact" && $0.source == .builtIn },
                       "Cursor's list, which has no /compact of its own")

        send("/summarize", from: store)
        try await waitUntil { terminal.submitted.count == 1 }
        XCTAssertEqual(terminal.writes, ["/summarize ", "\r"], "the name, a space, then Enter on its own")
        XCTAssertNil(store.pendingPromptsByThread[key]?.first, "a command is not shown as a message")

        send("/plan fix the build", from: store)
        try await waitUntil { terminal.submitted.count == 2 }
        XCTAssertEqual(terminal.submitted.last, "/plan fix the build", "its argument goes as typed")
        XCTAssertEqual(Array(terminal.writes.suffix(2)), ["/plan fix the build", "\r"])

        send("看一下 /tmp 里的文件", from: store)
        try await waitUntil { terminal.submitted.count == 3 }
        XCTAssertEqual(terminal.submitted.last, "看一下 /tmp 里的文件", "a prompt is typed as before")
    }

    func testAClaudeTabTypesACommandAsBefore() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let terminal = FakeAgentTerminal()
        let (store, _) = try await tab(server, program: "claude", title: "Claude Code", terminal: terminal)
        defer { store.shutdownAllTransports() }
        store.terminalInputPortOverride = { _ in terminal.port }
        XCTAssertEqual(store.composerCLI, .claude)

        send("/compact", from: store)
        try await waitUntil { terminal.submitted.count == 1 }
        XCTAssertEqual(terminal.submitted, ["/compact"])
        XCTAssertEqual(terminal.writes, ["/compact", "\r"])
    }
}
