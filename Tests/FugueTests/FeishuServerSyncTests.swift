import Foundation
import XCTest
@testable import Fugue
import FugueTestDefaults

/// Feishu topics streamed by fugue-server (`feishu_sync.v1`): the app hands the server its topic
/// store once and then runs no streaming of its own (no tick, no output- or hook-triggered syncs,
/// no route pushes); without such a server the app's sync engine streams as before.
/// Runs a scratch `fugue-server` (`server/target/debug`) in its own state directory, with the
/// Feishu bridge off on the server so nothing reaches Feishu. The app's coordinators use a mock
/// messaging layer and a no-op long connection, and never push an enabled bridge to the server.
@MainActor
final class FeishuServerSyncTests: XCTestCase {
    private var proc: Process?
    private var stateDir: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var previousRuntime: FugueServerClient?
    private var coordinators: [FeishuBridgeCoordinator] = []
    private var models: [WorkspaceModel] = []

    private final class NoOpTransport: FeishuLongConnectionTransport, @unchecked Sendable {
        var onStateChange: (@Sendable (FeishuConnectionState) -> Void)?
        var onInboundEvent: (@Sendable (FeishuInboundEvent) async -> [String: Any]?)?
        func start(preferences: FeishuBridgePreferences) {}
        func stop() {}
    }

    override func setUp() async throws {
        try await super.setUp()
        suiteName = TestDefaults.name("fugue-feishu-server-sync-" + UUID().uuidString)
        defaults = TestDefaults.suite(suiteName)
        previousRuntime = FugueServerRuntime.shared
        FugueServerRuntime.shared = nil
    }

    override func tearDown() async throws {
        FugueServerRuntime.shared = previousRuntime
        for coordinator in coordinators { coordinator.stop() }
        coordinators = []
        for model in models { model.detachAll() }
        models = []
        if let proc, proc.isRunning {
            proc.terminate()
            proc.waitUntilExit()
        }
        if let stateDir { try? FileManager.default.removeItem(at: stateDir) }
        if let suiteName { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        try await super.tearDown()
    }

    private func serverBinary() -> URL? {
        let debug = TestServerBinary.url(.debug)
        return FileManager.default.isExecutableFile(atPath: debug.path) ? debug : nil
    }

    private func runLoop(until timeout: TimeInterval, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    /// For async tests: waits without holding the main actor, so main-queue work can run.
    private func poll(until timeout: TimeInterval, condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    private func startServer() throws -> FugueServerClient {
        guard let bin = serverBinary() else {
            throw XCTSkip("fugue-server is not built (cargo build -p fugue-server)")
        }
        stateDir = URL(fileURLWithPath: "/tmp/fg-fsync-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = bin
        p.arguments = ["--state-dir", stateDir.path, "--http-bind", "none"]
        var env = ProcessInfo.processInfo.environment
        env["FUGUE_REMOTES_FILE"] = stateDir.appendingPathComponent("remotes.json").path
        p.environment = env
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        proc = p
        let sock = stateDir.appendingPathComponent("server.sock").path
        XCTAssertTrue(runLoop(until: 8) { FileManager.default.fileExists(atPath: sock) }, "fugue-server did not start")
        let client = FugueServerClient(stateDirectory: stateDir)
        XCTAssertTrue(runLoop(until: 4) { client.tryConnect() })
        XCTAssertTrue(runLoop(until: 4) { client.features != nil }, "the server did not say what it supports")
        return client
    }

    /// A window attached to a new session of the scratch server, and its one server-hosted pane.
    private func serverPane(_ client: FugueServerClient) throws -> (WorkspaceModel, TerminalPane) {
        let session = try client.createSession(label: "sync", cwd: "/tmp", command: rawInputCommand(["/bin/cat"]), cols: 80, rows: 24)
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false, sessionStore: WorkspaceSessionStore(),
                                   controlID: session.uuid, serverClient: client)
        model.attachToServerSession(session, client: client)
        models.append(model)
        let pane = try XCTUnwrap(model.focusedPane)
        XCTAssertTrue(pane.serverClient === client)
        XCTAssertNotNil(pane.serverBlockID)
        return (model, pane)
    }

    private static let preferences = FeishuBridgePreferences(
        enabled: false,
        appID: "cli_test_app",
        appSecret: "sec_sync",
        targetID: "ou_7d8a6e6df7621556ce0d21922b676706",
        receiveIDType: .openID,
        ownerOpenID: "ou_7d8a6e6df7621556ce0d21922b676706"
    )

    /// A coordinator over `models`. `enabled` turns the app's bridge on, which must happen while
    /// no server is the runtime: preferences changed in server mode are pushed to the server.
    private func makeCoordinator(
        models: [WorkspaceModel],
        enabled: Bool = false,
        messaging: MockFeishuMessaging = MockFeishuMessaging(),
        bind binding: FeishuTopicBinding? = nil
    ) -> FeishuBridgeCoordinator {
        XCTAssertFalse(enabled && FugueServerRuntime.shared != nil, "an enabled bridge must not reach the server")
        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: messaging,
            transport: NoOpTransport(),
            modelsProvider: { models }
        )
        coordinators.append(coordinator)
        coordinator.terminalCaptureProvider = { _ in "" }
        if let binding {
            coordinator.topicStore.setBinding(binding, for: binding.paneID)
            coordinator.topicStore.persistBindings(immediate: true)
        }
        var prefs = Self.preferences
        prefs.enabled = enabled
        coordinator.setPreferences(prefs)
        coordinator.scheduleEngine.calendarFileURL = nil
        coordinator.scheduleEngine.autoCalendarFileURL = nil
        return coordinator
    }

    private func binding(_ paneID: UUID, root: String, card: String) -> FeishuTopicBinding {
        var binding = FeishuTopicBinding(
            paneID: paneID,
            blockID: "block:\(paneID.uuidString.lowercased())",
            rootMessageID: root,
            streamingMessageID: card,
            workspaceName: "w",
            tabTitle: "t",
            agentName: "Claude Code",
            displayPath: "/tmp",
            activityState: .idle,
            lastSignature: "",
            lastUpdatedAt: Date()
        )
        binding.chatType = "p2p"
        binding.rootChatTypesByMessageID = [root: "p2p"]
        return binding
    }

    // MARK: - Tests

    func testTheServerAdvertisesTopicStreaming() throws {
        let client = try startServer()
        defer { client.disconnect() }
        XCTAssertTrue(client.supportsFeishuSync)
    }

    func testTheAppHandsItsTopicStoreToTheServerOnce() throws {
        let client = try startServer()
        defer { client.disconnect() }
        let (model, pane) = try serverPane(client)
        let blockID = try XCTUnwrap(pane.serverBlockID)
        let coordinator = makeCoordinator(models: [model], bind: binding(pane.id, root: "om_sync_root", card: "om_sync_card"))
        XCTAssertFalse(coordinator.serverRunsSync, "no server is the runtime yet")

        FugueServerRuntime.shared = client
        XCTAssertTrue(coordinator.serverRunsSync)
        let payload = coordinator.makeTopicImportPayload(client: client)
        XCTAssertEqual(payload["pane_blocks"] as? [String: String], [pane.id.uuidString: blockID])
        let stored = try XCTUnwrap(payload["defaults"] as? [String: Any])
        XCTAssertFalse(stored[FeishuTopicStore.bindingsDefaultsKey] is NSNull, "the bound topics are sent")
        XCTAssertTrue(stored[FeishuTopicStore.groupBindingsDefaultsKey] is NSNull, "an unset key is sent as null")

        coordinator.attachServerSync(client: client)
        XCTAssertTrue(runLoop(until: 5) { self.defaults.bool(forKey: FeishuBridgeCoordinator.topicsHandedToServerDefaultsKey) },
                      "the hand-over did not complete")

        let status = try client.feishuStatus()
        let bound = status.active_bindings.first { $0.block_id == blockID }
        XCTAssertEqual(bound?.root_message_id, "om_sync_root", "the server streams the app's topic in its terminal")
        XCTAssertNotNil(coordinator.topicStore.binding(for: pane.id), "the app keeps its own copy of the store")

        // The server takes the store only once; a later attach sends nothing.
        let again = try client.feishuTopicsImport(coordinator.makeTopicImportPayload(client: client))
        XCTAssertEqual(again["imported"] as? Bool, false)
        XCTAssertNotNil(again["reason"] as? String)
    }

    /// After an update from a Fugue that had no server, every terminal is a restored one: it has
    /// a new id, and the store still names the id it was saved with.
    func testTheHandOverFindsARestoredTerminalByTheIdItsStateWasSavedWith() throws {
        let client = try startServer()
        defer { client.disconnect() }
        let (model, pane) = try serverPane(client)
        let blockID = try XCTUnwrap(pane.serverBlockID)
        let savedID = UUID()
        pane.restoredFromPaneID = savedID
        let coordinator = makeCoordinator(models: [model], bind: binding(savedID, root: "om_saved_root", card: "om_saved_card"))
        _ = coordinator.topicStore.setGroupBinding(chatID: "oc_saved_group", chatName: "Saved", paneID: savedID)
        FugueServerRuntime.shared = client

        XCTAssertEqual(coordinator.serverBlockID(forStoredPane: savedID, client: client), blockID)
        XCTAssertEqual(coordinator.serverBlockID(forStoredPane: pane.id, client: client), blockID, "its own id still resolves")
        XCTAssertNil(coordinator.serverBlockID(forStoredPane: UUID(), client: client), "a terminal that is gone has no block")

        let payload = coordinator.makeTopicImportPayload(client: client)
        XCTAssertEqual(payload["pane_blocks"] as? [String: String], [savedID.uuidString: blockID])

        let reply = try client.feishuTopicsImport(payload)
        XCTAssertEqual(reply["imported"] as? Bool, true)
        XCTAssertEqual(reply["topics_dropped_unmapped"] as? Int, 0, "nothing the store named was dropped")
        let status = try client.feishuStatus()
        XCTAssertEqual(status.active_bindings.first { $0.block_id == blockID }?.root_message_id, "om_saved_root")
        XCTAssertEqual(status.group_bindings?.first { $0.chat_id == "oc_saved_group" }?.block_id, blockID,
                       "the group the saved terminal was bound to follows it")
    }

    func testInServerModeTheAppRunsNoStreamingAndPushesNoRoutes() async throws {
        let client = try startServer()
        defer { client.disconnect() }
        let (model, pane) = try serverPane(client)
        let messaging = MockFeishuMessaging()
        // The bridge runs in the app (local mode) with a bound topic: the tick timer runs.
        let coordinator = makeCoordinator(
            models: [model],
            enabled: true,
            messaging: messaging,
            bind: binding(pane.id, root: "om_srv_root", card: "om_srv_card")
        )
        XCTAssertNotNil(coordinator.syncEngine.tickTimer, "applyLifecycle started the app's streaming")

        // The server now runs and says it streams the topics; its status poll attaches.
        FugueServerRuntime.shared = client
        XCTAssertTrue(coordinator.serverRunsSync)
        coordinator.attachServerSyncIfNeeded()
        XCTAssertTrue(coordinator.serverSyncAttachedClient === client)
        XCTAssertNil(coordinator.syncEngine.tickTimer, "attaching stops the app's tick")
        let handedOver = await poll(until: 5) { self.defaults.bool(forKey: FeishuBridgeCoordinator.topicsHandedToServerDefaultsKey) }
        XCTAssertTrue(handedOver, "the hand-over did not complete")

        // No entry point starts the app's streaming again.
        coordinator.syncEngine.ensureTickTimer()
        XCTAssertNil(coordinator.syncEngine.tickTimer)
        coordinator.syncEngine.notifyBoundPaneOutputArrived(paneID: pane.id)
        XCTAssertNil(coordinator.syncEngine.tickTimer, "output wakes no tick")
        XCTAssertFalse(coordinator.syncEngine.handleAgentHook(paneID: pane.id, agent: "claude", event: "Stop"))
        coordinator.syncEngine.syncPane(pane.id)
        XCTAssertNil(coordinator.topicStore.paneStates[pane.id]?.queuedSyncForce, "no pane sync is queued")
        await coordinator.syncEngine.tickStreamingLoop()
        await coordinator.syncEngine.flushDirtyOutputPanes()
        await coordinator.syncEngine.refreshBoundTopicsForOutputDisplayToggle()
        await coordinator.syncEngine.refreshBoundTopicCardsForControlToggle()
        _ = await poll(until: 0.5) { false }
        XCTAssertNil(coordinator.syncEngine.tickTimer)
        XCTAssertTrue(messaging.postedCards.isEmpty)
        XCTAssertTrue(messaging.repliedCards.isEmpty)
        XCTAssertTrue(messaging.patchedCards.isEmpty, "the app sends no card of its own")

        // The routes are the server's: the app sends none, though it still holds the topic.
        XCTAssertNotNil(coordinator.topicStore.binding(for: pane.id), "the app's tick never finalized the topic")
        coordinator.syncTopicRoutesToServer(force: true)
        _ = await poll(until: 1) { false }
        XCTAssertEqual(try client.feishuStatus().topic_route_count, 0)
    }

    /// The pane menu's Feishu items ask the server, which streams the terminal: the app opens no
    /// second topic of its own for it.
    func testThePaneMenusFeishuItemsGoToTheServer() async throws {
        let client = try startServer()
        defer { client.disconnect() }
        let (model, pane) = try serverPane(client)
        let messaging = MockFeishuMessaging()
        let coordinator = makeCoordinator(models: [model], enabled: true, messaging: messaging)
        XCTAssertEqual(coordinator.paneTopicActions(for: pane), [], "no server is the runtime yet")
        FugueServerRuntime.shared = client

        XCTAssertEqual(coordinator.paneTopicActions(for: pane), [], "cat is no coding agent")
        var status = try client.feishuStatus()
        status.server_owned_blocks = [try XCTUnwrap(pane.serverBlockID)]
        coordinator.applyServerFeishuStatus(status)
        XCTAssertEqual(coordinator.paneTopicActions(for: pane), [.unbind], "a topic can be ended whatever runs now")

        // The scratch server's bridge is off, and its answer says so.
        coordinator.runPaneTopicAction(.unbind, for: pane)
        let answered = await poll(until: 5) { coordinator.statusBanner != nil }
        XCTAssertTrue(answered)
        XCTAssertEqual(coordinator.statusBanner?.message, "Feishu is disabled or not configured")
        XCTAssertEqual(coordinator.statusBanner?.isError, true)
        XCTAssertEqual(coordinator.paneTopicActions(for: pane), [], "the status read after it is the server's own")
        XCTAssertTrue(messaging.postedCards.isEmpty)
    }

    func testWithoutTheFeatureTheAppStreamsAndRoutesAsBefore() throws {
        // No server at all: the bridge starts the app's tick in applyLifecycle.
        let localModel = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        models.append(localModel)
        let local = makeCoordinator(models: [localModel], enabled: true, bind: binding(UUID(), root: "om_l_root", card: "om_l_card"))
        XCTAssertFalse(local.serverRunsSync)
        XCTAssertNotNil(local.syncEngine.tickTimer, "the app streams without a server")

        // A server that does not stream the topics (an older one): the app keeps streaming and
        // sends it the routes of its topics.
        let client = try startServer()
        defer { client.disconnect() }
        let (model, pane) = try serverPane(client)
        let coordinator = makeCoordinator(models: [model], enabled: true, bind: binding(pane.id, root: "om_old_root", card: "om_old_card"))
        client.setFeaturesForTesting(client.features?.subtracting([serverFeishuSyncFeature]))
        FugueServerRuntime.shared = client
        XCTAssertFalse(coordinator.serverRunsSync)
        coordinator.attachServerSyncIfNeeded()
        XCTAssertNil(coordinator.serverSyncAttachedClient)
        coordinator.syncEngine.ensureTickTimer()
        XCTAssertNotNil(coordinator.syncEngine.tickTimer, "the app's tick keeps running")
        coordinator.syncTopicRoutesToServer(force: true)
        XCTAssertTrue(runLoop(until: 5) { (try? client.feishuStatus().topic_route_count) == 2 },
                      "the app sends the routes of its topic (root and card)")
        XCTAssertFalse(defaults.bool(forKey: FeishuBridgeCoordinator.topicsHandedToServerDefaultsKey))
    }
}
