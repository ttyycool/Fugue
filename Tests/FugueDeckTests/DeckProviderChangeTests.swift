import XCTest
@testable import FugueDeck

/// Codex's provider changed in its config while Fugue Agents was open: a new conversation starts on
/// a model the present one has, not on the one picked or listed before (user report 2026-12-28).
@MainActor
final class DeckProviderChangeTests: XCTestCase {
    private static let local = DeckHostConfig.localMac.id

    private static func catalog(_ provider: String, _ models: [(String, [String], String)]) -> [String: Any] {
        ["platform": "macos", "agents": [[
            "id": "codex", "installed": true, "models_live": true, "model_provider": provider,
            "models": models.enumerated().map { index, model in
                ["id": model.0, "label": model.0, "efforts": model.1, "default_effort": model.2, "is_default": index == 0]
            },
        ] as [String: Any]]]
    }
    private static let gate = catalog("gate", [("gate-one", ["low", "high"], "high"), ("gate-two", ["low"], "low")])
    private static let openai = catalog("openai", [("gpt-a", ["low", "medium"], "medium"), ("gpt-b", ["high"], "high")])

    private func server(_ launched: @escaping @Sendable () -> [String: Any] = { [:] }) throws -> MockLocalControlServer {
        let server = try MockLocalControlServer()
        server.seedSession(
            id: "session:web", label: "fugue-web",
            windows: [.init(id: "window:w-1", label: "One", blockID: "block:b-1", programName: "claude", title: "Claude Code", cwd: "/tmp", statusState: "idle")])
        server.setListedFeatures(MockLocalControlServer.serverFeatures + ["agent_launch.v1", DeckServerFeatureName.codexAppServer])
        server.serverReplies["agent.catalog"] = { _ in .success(Self.gate) }
        server.serverReplies["agent.launch"] = { [weak server] params in
            .success((server?.openAgentWindow(params, program: "codex") ?? [:]).merging(launched()) { $1 })
        }
        return server
    }

    private func connected(_ server: MockLocalControlServer) async -> DeckStore {
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        // Never this Mac's own Codex, which would write a thread to the user's `~/.codex`: the
        // server hosts the app-server, and there is no other to fall back to.
        store.appServerRuntimes = []
        store.autoFetchAgentCatalog = true
        await store.connectHost(id: Self.local)
        _ = await waitUntil { store.agentCatalogByHost[Self.local] != nil }
        XCTAssertTrue(store.thisMacHostsAppServer && !store.deckRunsOwnAppServer(.codex))
        return store
    }

    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    private func newTab(_ store: DeckStore) -> DeckPendingTab {
        store.createNewTab(hostID: Self.local, sessionID: "session:web", cwd: "/tmp", agent: .codex)
    }

    func testANewTabReadsTheListAgainAndStartsOnAModelOfIt() async throws {
        let server = try server()
        defer { server.stop() }
        let store = await connected(server)
        defer { store.shutdownAllTransports() }
        server.serverReplies["agent.catalog"] = { _ in .success(Self.openai) }
        let tab = newTab(store)
        XCTAssertEqual(tab.selectedModelID, "gate-one", "what was known when it opened")
        let read = await waitUntil { store.effectiveComposerSelectedModelID == "gpt-a" }
        XCTAssertTrue(read, "without the picker being opened")

        await store.launchAgentInPendingTab(tabID: tab.id, agent: .codex)
        let launch = try XCTUnwrap(server.serverCalls("agent.launch").first)
        XCTAssertEqual(launch["model"] as? String, "gpt-a")
        XCTAssertEqual(launch["effort"] as? String, "medium", "it has no High")
    }

    func testAPickThatIsStillOfferedStays() async throws {
        let server = try server()
        defer { server.stop() }
        let store = await connected(server)
        defer { store.shutdownAllTransports() }
        let local = store.offeredModel("gate-two", effort: "low", agent: .codex, isLocal: true)
        XCTAssertEqual(local.modelID, "gate-two")
        XCTAssertEqual(local.effort, "low")
        // Claude Code takes names its list does not have, and an unread list says nothing.
        XCTAssertEqual(store.offeredModel("claude-x", effort: "high", agent: .claude, isLocal: true).modelID, "claude-x")
        store.agentCatalogByHost = [:]
        XCTAssertEqual(store.offeredModel("gone", effort: "high", agent: .codex, isLocal: true).modelID, "gone")
    }

    /// The draft of a new conversation, sent before the new list came: the server puts it right,
    /// and the conversation is on what it says.
    func testTheServersModelIsTheConversations() async throws {
        let server = try server { ["model_replaced": ["asked": "gate-one", "used": "gpt-a"]] }
        defer { server.stop() }
        let store = await connected(server)
        defer { store.shutdownAllTransports() }
        let tab = newTab(store)
        await store.launchAgentInPendingTab(tabID: tab.id, agent: .codex)
        XCTAssertEqual(server.serverCalls("agent.launch").first?["model"] as? String, "gate-one")
        let key = try XCTUnwrap(store.activeThreadKey)
        XCTAssertEqual(store.selectedModelByThread[key], "gpt-a")
        XCTAssertNil(store.selectedEffortByThread[key])
        XCTAssertTrue(store.replacedModelByThread.isEmpty)
    }
}
