import Foundation
import XCTest
import FugueControlProtocol
@testable import Fugue
import FugueTestDefaults

/// Topic routes kept by fugue-server (`feishu_routes.v1`): what this app reads from it, what it
/// sends when it opens or restores a tab, and what a saved session keeps of them.
final class FeishuServerRoutesTests: XCTestCase {
    // MARK: - What the server sends

    func testTheRoutesDecodeAndMissingPartsAreEmpty() throws {
        let json = """
        {"configured": true, "editable": true,
         "routes": [{"block_id": "block:AA", "session_id": "session:S", "chat_id": "oc_dispatch", "chat_name": "Dispatch",
                     "chat_mode": "topic", "routed_at": "2026-12-18T10:00:00Z", "state": "bound", "root_message_id": "om_root"},
                    {"block_id": "block:BB", "chat_id": "oc_other", "state": "pending"}],
         "flat": [{"block_id": "block:CC", "chat_id": "oc_flat", "chat_name": "Flat"}],
         "session_defaults": [{"session_id": "session:S", "chat_id": "oc_dispatch", "chat_name": "Dispatch"}],
         "chats": [{"id": "oc_dispatch", "name": "Dispatch", "chat_mode": "topic", "recent": true}, {"id": "oc_other"}],
         "a_later_field": 1}
        """
        let routes = try JSONDecoder().decode(ServerFeishuRoutesDTO.self, from: Data(json.utf8))
        XCTAssertTrue(routes.configured)
        XCTAssertTrue(routes.editable)
        XCTAssertEqual(routes.routes.map(\.state), ["bound", "pending"])
        XCTAssertEqual(routes.routes[0].root_message_id, "om_root")
        XCTAssertNil(routes.routes[1].chat_name, "a route may come without the group's name")
        XCTAssertEqual(routes.flat.first?.chat_id, "oc_flat")
        XCTAssertEqual(routes.session_defaults.first?.session_id, "session:S")
        XCTAssertEqual(routes.chats.map(\.recent), [true, nil])

        let empty = try JSONDecoder().decode(ServerFeishuRoutesDTO.self, from: Data("{}".utf8))
        XCTAssertEqual(empty, ServerFeishuRoutesDTO(), "an answer with nothing in it is no routes, not an error")
        XCTAssertFalse(empty.configured)
    }

    // MARK: - What a new or restored tab is opened with

    func testANewTabsRouteIsNoneOrAGroupOrLeftToTheServer() throws {
        XCTAssertEqual(ServerNewTabFeishuRoute.none.jsonValue as? String, "none")
        let group = FeishuGroupDefaultRoute(chatID: "oc_dispatch", chatName: "Dispatch", chatMode: "topic")
        let sent = try XCTUnwrap(ServerNewTabFeishuRoute.chat(group).jsonValue as? [String: Any])
        XCTAssertEqual(sent["chat_id"] as? String, "oc_dispatch")
        XCTAssertEqual(sent["chat_name"] as? String, "Dispatch")
        XCTAssertEqual(sent["chat_mode"] as? String, "topic")
        let plain = FeishuGroupDefaultRoute(chatID: "oc_plain", chatName: "Plain", chatMode: nil)
        XCTAssertNil((ServerNewTabFeishuRoute.chat(plain).jsonValue as? [String: Any])?["chat_mode"], "an unknown mode is left out")

        XCTAssertNil(FeishuNewTabRouteBehavior.inheritGroupDefault.serverRoute, "the server gives the tab its session's default")
        XCTAssertEqual(FeishuNewTabRouteBehavior.none.serverRoute, ServerNewTabFeishuRoute.none)
        XCTAssertEqual(FeishuNewTabRouteBehavior.group(group).serverRoute, .chat(group))
    }

    func testARestoredTabGoesBackToItsRouteOrToNoneWhenTheRoutesWereSaved() {
        let group = FeishuGroupDefaultRoute(chatID: "oc_dispatch", chatName: "Dispatch", chatMode: "topic")
        let pane = SessionRestoreSnapshot.Pane(cwd: "/tmp")
        let routed = SessionRestoreSnapshot.Tab(label: "a", layout: .pane(pane), floating: [], focusedPane: 0, feishuRoute: group)
        let unrouted = SessionRestoreSnapshot.Tab(label: "b", layout: .pane(pane), floating: [], focusedPane: 0)

        XCTAssertEqual(routed.restoredFeishuRoute(routesRecorded: true), .chat(group))
        XCTAssertEqual(unrouted.restoredFeishuRoute(routesRecorded: true), ServerNewTabFeishuRoute.none,
                       "saved with the routes and without one: the tab had none, so it does not pick up the session's default")
        XCTAssertNil(unrouted.restoredFeishuRoute(routesRecorded: false),
                     "saved without the routes: the tab's route is not known, so it inherits like a new tab")
        XCTAssertEqual(routed.restoredFeishuRoute(routesRecorded: false), .chat(group))
    }

    // MARK: - What a saved session keeps

    func testASavedSessionKeepsItsTabsRoutesAndOlderSnapshotsStillDecode() throws {
        let group = FeishuGroupDefaultRoute(chatID: "oc_dispatch", chatName: "Dispatch", chatMode: "topic")
        let pane = SessionRestoreSnapshot.Pane(cwd: "/tmp")
        let session = SessionRestoreSnapshot.Session(
            name: "work", cwd: "/tmp",
            tabs: [
                .init(label: "a", layout: .pane(pane), floating: [], focusedPane: 0, feishuRoute: group),
                .init(label: "b", layout: .pane(pane), floating: [], focusedPane: 0)
            ],
            selectedTab: 0, feishuDefaultRoute: group, feishuRoutesRecorded: true
        )
        let data = try JSONEncoder().encode(session)
        let back = try JSONDecoder().decode(SessionRestoreSnapshot.Session.self, from: data)
        XCTAssertEqual(back, session)
        XCTAssertEqual(back.tabs[0].feishuRoute, group)
        XCTAssertNil(back.tabs[1].feishuRoute)
        XCTAssertEqual(back.feishuRoutesRecorded, true)

        // A snapshot saved before tabs carried routes: no key at all.
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "feishuRoutesRecorded")
        var tabs = try XCTUnwrap(object["tabs"] as? [[String: Any]])
        for index in tabs.indices { tabs[index].removeValue(forKey: "feishuRoute") }
        object["tabs"] = tabs
        let older = try JSONDecoder().decode(SessionRestoreSnapshot.Session.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(older.feishuRoutesRecorded)
        XCTAssertNil(older.tabs[0].feishuRoute)
        XCTAssertNil(older.tabs[0].restoredFeishuRoute(routesRecorded: older.feishuRoutesRecorded == true),
                     "an older snapshot's tabs inherit their session's default")
    }
}

/// The same against a scratch `fugue-server` (`server/target/debug`) in its own state directory,
/// with the Feishu bridge off on the server so nothing reaches Feishu: what needs no answer from
/// Feishu (session defaults, a restored tab's route, clearing, what the card and the saved
/// session show) runs for real, and what does (checking a group) is refused by the server and
/// must come back as the server's refusal.
@MainActor
final class FeishuServerRoutesLiveTests: XCTestCase {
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

    private static let group = FeishuGroupDefaultRoute(chatID: "oc_dispatch", chatName: "Dispatch", chatMode: "topic")

    override func setUp() async throws {
        try await super.setUp()
        suiteName = TestDefaults.name("fugue-feishu-server-routes-" + UUID().uuidString)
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

    private func runLoop(until timeout: TimeInterval, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    /// Waits without holding the main actor, so main-queue work can run.
    private func poll(until timeout: TimeInterval, condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    /// `fakeBot`: the server gets a bot that posts nowhere (`feishu.debug_fake`, debug builds
    /// started with `FUGUE_DEBUG_FAKE_FEISHU=1`): its bridge is on and its groups are the ones
    /// given, kept in memory, so what asks Feishu is answered and nothing reaches Feishu.
    private func startServer(fakeBot: Bool = false) throws -> FugueServerClient {
        let bin = TestServerBinary.url(.debug)
        guard FileManager.default.isExecutableFile(atPath: bin.path) else {
            throw XCTSkip("fugue-server is not built (cargo build -p fugue-server)")
        }
        stateDir = URL(fileURLWithPath: "/tmp/fg-frte-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = bin
        p.arguments = ["--state-dir", stateDir.path, "--http-bind", "none"]
        var env = ProcessInfo.processInfo.environment
        env["FUGUE_REMOTES_FILE"] = stateDir.appendingPathComponent("remotes.json").path
        if fakeBot { env["FUGUE_DEBUG_FAKE_FEISHU"] = "1" }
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
        if fakeBot {
            _ = try client.callRaw(method: "feishu.debug_fake", params: ["chats": [
                ["chat_id": "oc_team", "name": "Team Room", "chat_mode": "topic"],
                ["chat_id": "oc_ops", "name": "Ops", "chat_mode": "group"],
                ["chat_id": "oc_direct", "name": "Ada", "chat_mode": "p2p"]
            ]])
        }
        return client
    }

    /// A window attached to `session` of the scratch server, and its one server-hosted pane.
    private func window(on session: ServerSessionSnapshotDTO, client: FugueServerClient) throws -> (WorkspaceModel, TerminalPane) {
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false, sessionStore: WorkspaceSessionStore(),
                                   controlID: session.uuid, serverClient: client)
        model.attachToServerSession(session, client: client)
        models.append(model)
        let pane = try XCTUnwrap(model.focusedPane)
        XCTAssertTrue(pane.serverClient === client)
        XCTAssertNotNil(pane.serverBlockID)
        return (model, pane)
    }

    private func makeCoordinator(models: [WorkspaceModel]) -> FeishuBridgeCoordinator {
        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: MockFeishuMessaging(),
            transport: NoOpTransport(),
            modelsProvider: { models }
        )
        coordinators.append(coordinator)
        coordinator.terminalCaptureProvider = { _ in "" }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: false,
            appID: "cli_test_app",
            appSecret: "sec_routes",
            targetID: "ou_7d8a6e6df7621556ce0d21922b676706",
            receiveIDType: .openID,
            ownerOpenID: "ou_7d8a6e6df7621556ce0d21922b676706"
        ))
        coordinator.scheduleEngine.calendarFileURL = nil
        coordinator.scheduleEngine.autoCalendarFileURL = nil
        for model in models { model.feishuBridge = coordinator }
        return coordinator
    }

    /// The coordinator has read the server's routes.
    private func follow(_ coordinator: FeishuBridgeCoordinator, _ client: FugueServerClient) async {
        FugueServerRuntime.shared = client
        coordinator.attachServerRoutesIfNeeded()
        let read = await poll(until: 5) { coordinator.serverTopicRoutes != nil }
        XCTAssertTrue(read, "the server's routes were not read")
    }

    // MARK: - Tests

    func testTheServerKeepsTheRoutesAndTheAppShowsThem() async throws {
        let client = try startServer()
        defer { client.disconnect() }
        XCTAssertTrue(client.supportsFeishuRoutes, "the server keeps topic routes")
        let session = try client.createSession(label: "routes", cwd: "/tmp", command: ["/bin/cat"], cols: 80, rows: 24)
        let (model, pane) = try window(on: session, client: client)
        let coordinator = makeCoordinator(models: [model])
        guard case .app = coordinator.topicRoutesOwner else { return XCTFail("with no server the app's own store keeps the routes") }

        await follow(coordinator, client)
        guard case .server = coordinator.topicRoutesOwner else { return XCTFail("the server keeps the routes") }
        XCTAssertTrue(coordinator.topicRoutingAvailable)
        XCTAssertEqual(coordinator.paneRouteDisplayState(for: pane.id), .directMessage)
        XCTAssertNil(coordinator.routedChatID(forPane: pane.id))
        XCTAssertEqual(try client.feishuRoutesGet().routes, [])

        // The app's own store is not what the card shows any more.
        coordinator.topicStore.setPaneRoute(chatID: "oc_app_only", chatName: "App", chatMode: nil, paneID: pane.id)
        XCTAssertEqual(coordinator.paneRouteDisplayState(for: pane.id), .directMessage)
    }

    func testASessionsDefaultGroupIsKeptByTheServerAndFollowedFromIt() async throws {
        let client = try startServer()
        defer { client.disconnect() }
        let session = try client.createSession(label: "routes", cwd: "/tmp", command: ["/bin/cat"], cols: 80, rows: 24)
        let (model, _) = try window(on: session, client: client)
        let coordinator = makeCoordinator(models: [model])
        await follow(coordinator, client)

        _ = try coordinator.setSessionDefaultRoute(FeishuDiscoveredChat(id: "oc_dispatch", name: "Dispatch", chatMode: "topic"), for: model)
        XCTAssertEqual(model.feishuDefaultRoute?.chatID, "oc_dispatch", "the session shows it at once")
        let sessionID = model.serverSessionID
        let kept = await poll(until: 5) {
            (try? client.feishuRoutesGet())?.session_defaults.contains { $0.session_id == sessionID && $0.chat_id == "oc_dispatch" } == true
        }
        XCTAssertTrue(kept, "the server did not take the session's default group")
        let settled = await poll(until: 5) { coordinator.pendingServerSessionRoutePushes == 0 }
        XCTAssertTrue(settled)
        XCTAssertEqual(model.feishuDefaultRoute?.chatID, "oc_dispatch", "the server's copy did not undo it")

        // Another client clears it on the server: this window follows.
        try client.feishuSessionRouteSet(sessionID: sessionID, route: nil)
        coordinator.refreshServerRoutes(client: client)
        let followed = await poll(until: 5) { model.feishuDefaultRoute == nil }
        XCTAssertTrue(followed, "the window kept a default group the server no longer has")
    }

    func testASplitTabSavedAndRestoredKeepsItsGroupInEveryPane() async throws {
        let client = try startServer()
        defer { client.disconnect() }
        let session = try client.createSession(label: "routes", cwd: "/tmp", command: ["/bin/cat"], cols: 80, rows: 24,
                                               feishuRoute: .chat(Self.group))
        let (model, pane) = try window(on: session, client: client)
        model.terminalSession.startupCommand = "/bin/cat"
        let coordinator = makeCoordinator(models: [model])
        await follow(coordinator, client)
        let split = try model.newServerSplitPane(
            client: client, anchorBlockID: try XCTUnwrap(pane.serverBlockID), direction: .right, ratio: 0.5,
            cwd: "/tmp", command: nil, focus: true
        )
        model.session.insertSplitPaneInAnyTab(direction: .right, anchor: pane.id, added: split, tabIndex: 0, ratio: 0.5, rebalance: false)
        coordinator.refreshServerRoutes(client: client)
        let shown = await poll(until: 5) { coordinator.routedChatID(forPane: split.id) == "oc_dispatch" }
        XCTAssertTrue(shown, "the split does not follow the pane it was split from")

        // Saved, and opened again as after a restart (`restoreSessionsOnServer`).
        let record = try XCTUnwrap(model.sessionRestoreRecord(capture: { _ in SessionRestoreSnapshot.Pane(cwd: "/tmp") }))
        let again = try client.createSession(
            label: "restored", cwd: "/tmp", command: ["/bin/cat"], cols: 80, rows: 24, restored: true,
            feishuRoute: record.tabs.first?.restoredFeishuRoute(routesRecorded: record.feishuRoutesRecorded == true)
        )
        let (restored, _) = try window(on: again, client: client)
        restored.terminalSession.startupCommand = "/bin/cat"
        XCTAssertEqual(restored.restoreOnServer(record), 1)
        let blocks = restored.tabs[0].paneIDs.compactMap { restored.panes[$0]?.serverBlockID }
        XCTAssertEqual(blocks.count, 2)
        for block in blocks {
            XCTAssertEqual(try client.feishuRouteStatus(blockID: block)["chat_id"] as? String, "oc_dispatch", block)
        }
    }

    func testARestoredTabComesBackWithItsRouteAndASavedSessionKeepsIt() async throws {
        let client = try startServer()
        defer { client.disconnect() }
        // What `restoreSessionsOnServer` sends for a saved session with a default group whose
        // first tab was routed.
        let session = try client.createSession(label: "routes", cwd: "/tmp", command: ["/bin/cat"], cols: 80, rows: 24,
                                               restored: true, feishuDefaultRoute: Self.group, feishuRoute: .chat(Self.group))
        let (model, pane) = try window(on: session, client: client)
        let blockID = try XCTUnwrap(pane.serverBlockID)
        let coordinator = makeCoordinator(models: [model])
        await follow(coordinator, client)

        let held = try client.feishuRoutesGet()
        XCTAssertEqual(held.routes.map(\.chat_id), ["oc_dispatch"])
        XCTAssertEqual(held.routes.first?.block_id.lowercased(), blockID.lowercased())
        XCTAssertEqual(held.routes.first?.state, "pending", "no topic is open in the group yet")
        XCTAssertEqual(held.session_defaults.map(\.chat_id), ["oc_dispatch"])
        XCTAssertNotEqual(held.chats.first { $0.id == "oc_dispatch" }?.recent, true, "a route handed back is not a recent choice")

        // The card and the window show the server's.
        guard case .pending(let route) = coordinator.paneRouteDisplayState(for: pane.id) else {
            return XCTFail("the card does not show the tab's route: \(coordinator.paneRouteDisplayState(for: pane.id))")
        }
        XCTAssertEqual(route.chatID, "oc_dispatch")
        XCTAssertEqual(route.chatName, "Dispatch")
        XCTAssertEqual(coordinator.routedChatID(forPane: pane.id), "oc_dispatch")
        XCTAssertEqual(model.feishuDefaultRoute, Self.group, "the window took the session's default from the server")
        XCTAssertEqual(coordinator.existingTabsDifferingFromDefaultCount(in: model), 0)

        // `fugue feishu route` asked of the app answers from the server.
        let status = try await coordinator.routeStatus(ofPane: pane.id)
        XCTAssertEqual(status["state"] as? String, "pending")
        XCTAssertEqual(status["chat_id"] as? String, "oc_dispatch")
        XCTAssertEqual(status["pane_id"] as? String, pane.id.uuidString)

        // The saved session carries the route, so the next server gets it back.
        let record = try XCTUnwrap(model.sessionRestoreRecord(capture: { _ in SessionRestoreSnapshot.Pane(cwd: "/tmp") }))
        XCTAssertEqual(record.feishuRoutesRecorded, true)
        XCTAssertEqual(record.tabs.first?.feishuRoute, Self.group)
        XCTAssertEqual(record.feishuDefaultRoute, Self.group)
        XCTAssertEqual(record.tabs.first?.restoredFeishuRoute(routesRecorded: true), .chat(Self.group))

        // Clearing goes to the server and shows at once.
        let cleared = try await coordinator.clearRoute(ofPane: pane.id)
        XCTAssertEqual(cleared["cleared"] as? Bool, true)
        XCTAssertEqual(cleared["previous_chat_id"] as? String, "oc_dispatch")
        XCTAssertEqual(coordinator.paneRouteDisplayState(for: pane.id), .directMessage)
        XCTAssertEqual(try client.feishuRoutesGet().routes, [])
        let after = try XCTUnwrap(model.sessionRestoreRecord(capture: { _ in SessionRestoreSnapshot.Pane(cwd: "/tmp") }))
        XCTAssertNil(after.tabs.first?.feishuRoute)
        XCTAssertEqual(after.tabs.first?.restoredFeishuRoute(routesRecorded: after.feishuRoutesRecorded == true), ServerNewTabFeishuRoute.none,
                       "restored again, the tab stays without a route instead of picking up the session's default")
    }

    func testARestoredTabSavedWithoutARouteDoesNotInheritOne() async throws {
        let client = try startServer()
        defer { client.disconnect() }
        let session = try client.createSession(label: "routes", cwd: "/tmp", command: ["/bin/cat"], cols: 80, rows: 24,
                                               restored: true, feishuDefaultRoute: Self.group, feishuRoute: ServerNewTabFeishuRoute.none)
        let held = try client.feishuRoutesGet()
        XCTAssertEqual(held.routes, [], "the tab was saved without a route")
        XCTAssertEqual(held.session_defaults.map(\.session_id), [session.session_id])
    }

    /// What the card and the CLI do in a server-backed app, with a bot on the server: a group is
    /// checked and a tab routed by the server, the groups offered are the server's, and a new
    /// tab takes its session's default group from the server unless it opts out.
    func testWithABotTheServerChecksRoutesAndGivesNewTabsTheirSessionsGroup() async throws {
        let client = try startServer(fakeBot: true)
        defer { client.disconnect() }
        let session = try client.createSession(label: "routes", cwd: "/tmp", command: ["/bin/cat"], cols: 80, rows: 24)
        let (model, pane) = try window(on: session, client: client)
        let coordinator = makeCoordinator(models: [model])
        await follow(coordinator, client)
        XCTAssertTrue(coordinator.isTopicRoutingConfigured, "the server's bot counts, not this app's settings")
        XCTAssertTrue(coordinator.isTopicRoutingEditable)

        // The groups to choose from are the server's: no direct chat, topic groups first.
        let listed = await coordinator.refreshRoutableChats()
        XCTAssertNil(listed.errorMessage)
        XCTAssertEqual(coordinator.routableTopicChats.map(\.id), ["oc_team", "oc_ops"])
        XCTAssertFalse(coordinator.routableChatsNeverListed)

        // Checking a group asks the server's bot.
        let chat = try await coordinator.validatePaneRouteChat("oc_team")
        XCTAssertEqual(chat.name, "Team Room")
        XCTAssertEqual(chat.chatMode, "topic")
        do {
            _ = try await coordinator.validatePaneRouteChat("oc_direct")
            XCTFail("a direct chat passed as a group")
        } catch let failure as LocalControlFailure {
            XCTAssertEqual(failure.code, .badRequest)
            XCTAssertTrue(failure.message.contains("direct chat"), failure.message)
        }

        // Routing a tab (the card's picker, `fugue feishu route --chat`).
        let status = try await coordinator.routeTabFromSettings(paneID: pane.id, to: FeishuDiscoveredChat(id: "oc_team", name: "Team Room", chatMode: "topic"))
        XCTAssertEqual(status["chat_id"] as? String, "oc_team")
        XCTAssertEqual(status["state"] as? String, "pending", "no agent runs in the tab, so its next topic opens there")
        XCTAssertEqual(status["pane_id"] as? String, pane.id.uuidString)
        guard case .pending(let route) = coordinator.paneRouteDisplayState(for: pane.id) else {
            return XCTFail("the card does not show the route: \(coordinator.paneRouteDisplayState(for: pane.id))")
        }
        XCTAssertEqual(route.chatName, "Team Room")
        XCTAssertTrue(coordinator.isRecentRouteChat("oc_team"), "a group just chosen is a recent one")
        XCTAssertNil(coordinator.topicStore.paneRoute(forPane: pane.id), "the app's own store was not written")

        // The session's default group: new tabs take it from the server.
        _ = try coordinator.setSessionDefaultRoute(FeishuDiscoveredChat(id: "oc_ops", name: "Ops", chatMode: "group"), for: model)
        let sessionID = model.serverSessionID
        let kept = await poll(until: 5) {
            coordinator.pendingServerSessionRoutePushes == 0
                && coordinator.serverTopicRoutes?.session_defaults.contains { $0.session_id.caseInsensitiveCompare(sessionID) == .orderedSame } == true
        }
        XCTAssertTrue(kept, "the server did not take the session's default group")
        XCTAssertEqual(coordinator.existingTabsDifferingFromDefaultCount(in: model), 1, "the first tab goes to another group")

        let cat = TerminalLaunchCommand(arguments: ["/bin/cat"])
        let inheriting = try XCTUnwrap(model.newTab(cwd: "/tmp", command: cat, label: "inherits", focus: false))
        let optedOut = try XCTUnwrap(model.newTab(cwd: "/tmp", command: cat, label: "opted out", focus: false, feishuRouteBehavior: .none))
        coordinator.refreshServerRoutes(client: client)
        let shown = await poll(until: 5) { coordinator.routedChatID(forPane: inheriting.id) == "oc_ops" }
        XCTAssertTrue(shown, "the new tab did not take its session's default group")
        XCTAssertNil(coordinator.routedChatID(forPane: optedOut.id), "a tab opened without a route has none")
        XCTAssertNil(coordinator.topicStore.paneRoute(forPane: inheriting.id), "the server gave the route; the app's store has none")
        let inherited = try XCTUnwrap(coordinator.inheritedRouteStatus(ofNewPane: inheriting.id, in: model), "the `new` reply reports the inherited route")
        XCTAssertEqual(inherited["chat_id"] as? String, "oc_ops")
        XCTAssertNil(coordinator.inheritedRouteStatus(ofNewPane: optedOut.id, in: model))

        // "Apply to existing tabs" moves the tabs that differ to the session's group.
        let applied = await coordinator.applySessionDefaultRouteToExistingTabs(in: model)
        XCTAssertTrue(applied.failed.isEmpty, "\(applied.failed)")
        let moved = await poll(until: 5) { coordinator.existingTabsDifferingFromDefaultCount(in: model) == 0 }
        XCTAssertTrue(moved, "some tab still differs from the session's group")
        XCTAssertEqual(coordinator.routedChatID(forPane: pane.id), "oc_ops")
        XCTAssertEqual(coordinator.routedChatID(forPane: optedOut.id), "oc_ops")
    }

    func testARefusalOfTheServerComesBackAsItsOwn() async throws {
        let client = try startServer()
        defer { client.disconnect() }
        let session = try client.createSession(label: "routes", cwd: "/tmp", command: ["/bin/cat"], cols: 80, rows: 24)
        let (model, pane) = try window(on: session, client: client)
        let coordinator = makeCoordinator(models: [model])
        await follow(coordinator, client)

        // The scratch server has no bot, so it cannot ask Feishu about a group: it says so.
        do {
            _ = try await coordinator.validatePaneRouteChat("oc_dispatch")
            XCTFail("a server without a bot checked a group")
        } catch let failure as LocalControlFailure {
            XCTAssertFalse(failure.message.isEmpty)
            XCTAssertFalse(failure.message.contains("newer fugue-server"), "the server keeps routes; the refusal is its own: \(failure.message)")
        }
        // A malformed id never reaches Feishu.
        do {
            _ = try await coordinator.validatePaneRouteChat("not-a-chat")
            XCTFail("a malformed chat id passed")
        } catch let failure as LocalControlFailure {
            XCTAssertEqual(failure.code, .badRequest)
        }
        XCTAssertEqual(coordinator.paneRouteDisplayState(for: pane.id), .directMessage)
    }
}
