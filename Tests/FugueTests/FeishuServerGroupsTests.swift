import Foundation
import XCTest
import FugueControlProtocol
@testable import Fugue
import FugueTestDefaults

/// Flat groups, `/share`, `/primary` and the owner kept by fugue-server (`feishu_groups.v1`):
/// the tab menu's group binding goes to `feishu.groups.*` and shows the server's bindings, and
/// the app adopts the owner the server recorded; without the feature the app's own topic store
/// answers as before.
/// Runs a scratch `fugue-server` (`server/target/debug`) in its own state directory, with the
/// Feishu bridge off on the server so nothing reaches Feishu. The app's coordinators use a mock
/// messaging layer and a no-op long connection, and never push an enabled bridge to the server.
@MainActor
final class FeishuServerGroupsTests: XCTestCase {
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
        suiteName = TestDefaults.name("fugue-feishu-server-groups-" + UUID().uuidString)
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

    private func startServer(prepareStateDir: ((URL) throws -> Void)? = nil) throws -> FugueServerClient {
        guard let bin = serverBinary() else {
            throw XCTSkip("fugue-server is not built (cargo build -p fugue-server)")
        }
        stateDir = URL(fileURLWithPath: "/tmp/fg-fgrp-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        try prepareStateDir?(stateDir)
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
        let session = try client.createSession(label: "sync", cwd: "/tmp", command: ["/bin/cat"], cols: 80, rows: 24)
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

    // MARK: - Tests

    private func status(groups: [ServerFeishuGroupBindingDTO], owner: String? = nil, pairing: UInt64? = nil) -> ServerFeishuStatusDTO {
        ServerFeishuStatusDTO(
            enabled: false, connection_state: "disabled", bot_name: nil, bot_open_id: nil, web_terminal_url: nil,
            relay_state: "disconnected", relay_tunnel_id: nil, active_bindings: [], last_error: nil,
            group_bindings: groups, owner_open_id: owner, receive_id: nil, receive_id_type: nil, pairing_revision: pairing
        )
    }

    func testTheServerAdvertisesGroups() throws {
        let client = try startServer()
        defer { client.disconnect() }
        XCTAssertTrue(client.supportsFeishuGroups)
        XCTAssertTrue(client.features?.contains("feishu_groups.rebind.v1") == true)
        let status = try client.feishuStatus()
        XCTAssertEqual(status.group_bindings, [], "the status lists the server's flat groups")
        XCTAssertNotNil(status.pairing_revision)
    }

    func testTheTabMenuShowsTheServersBindingAndReleasesThroughTheServer() async throws {
        let client = try startServer()
        defer { client.disconnect() }
        let (model, pane) = try serverPane(client)
        let blockID = try XCTUnwrap(pane.serverBlockID)
        let coordinator = makeCoordinator(models: [model])
        // The app's own store binds the pane to another group: with the server it is not consulted.
        _ = coordinator.topicStore.setGroupBinding(chatID: "oc_app", chatName: "App", paneID: pane.id)
        XCTAssertEqual(coordinator.groupBinding(forPane: pane.id)?.chatID, "oc_app", "no server yet: the app's binding")

        FugueServerRuntime.shared = client
        coordinator.noteServerGroups(status(groups: [ServerFeishuGroupBindingDTO(chat_id: "oc_server", chat_name: "Server Group", block_id: blockID)]))
        XCTAssertEqual(coordinator.groupBinding(forPane: pane.id)?.chatID, "oc_server")
        XCTAssertEqual(coordinator.groupBinding(forPane: pane.id)?.chatName, "Server Group")

        // Releasing goes to the server (which has no such group) and refreshes from its status.
        await coordinator.unbindGroupFromTabMenu(chatID: "oc_server")
        XCTAssertNil(coordinator.groupBinding(forPane: pane.id), "the server's empty list replaced the stale one")
        XCTAssertNotNil(coordinator.topicStore.groupBinding(forChat: "oc_app"), "the app's store was left alone")
    }

    func testTheAppAdoptsTheOwnerTheServerRecorded() throws {
        let client = try startServer()
        defer { client.disconnect() }
        let coordinator = makeCoordinator(models: [])
        coordinator.updatePreferences { $0.ownerOpenID = "" }
        FugueServerRuntime.shared = client
        coordinator.noteServerGroups(status(groups: [], owner: "ou_server_owner", pairing: 2))
        XCTAssertEqual(coordinator.preferences.trimmedOwnerOpenID, "ou_server_owner")
        // A recorded owner is never replaced.
        coordinator.noteServerGroups(status(groups: [], owner: "ou_someone_else", pairing: 3))
        XCTAssertEqual(coordinator.preferences.trimmedOwnerOpenID, "ou_server_owner")
    }

    func testTheAppAdoptsTheTargetTheServerPairedWith() throws {
        let client = try startServer()
        defer { client.disconnect() }
        let coordinator = makeCoordinator(models: [])
        coordinator.updatePreferences { $0.targetID = "" }
        FugueServerRuntime.shared = client
        var paired = status(groups: [], owner: "ou_7d8a6e6df7621556ce0d21922b676706", pairing: 2)
        paired.receive_id = "oc_paired_group"
        paired.receive_id_type = "chat_id"
        coordinator.noteServerGroups(paired)
        XCTAssertEqual(coordinator.preferences.trimmedTargetID, "oc_paired_group")
        XCTAssertEqual(coordinator.preferences.receiveIDType, .chatID)
    }

    func testTopicTitlesGoToTheServerForItsPanes() async throws {
        let client = try startServer()
        defer { client.disconnect() }
        XCTAssertTrue(client.features?.contains(FeishuBridgeCoordinator.serverTopicTitleFeature) == true)
        let (model, pane) = try serverPane(client)
        let coordinator = makeCoordinator(models: [model])
        FugueServerRuntime.shared = client
        do {
            _ = try await coordinator.forwardTopicTitleToServer(paneID: pane.id, title: "Release prep")
            XCTFail("the server has no topic for this terminal")
        } catch let failure as LocalControlFailure {
            XCTAssertEqual(failure.code, .notFound)
        }
        let unknown = try await coordinator.forwardTopicTitleToServer(paneID: UUID(), title: "x")
        XCTAssertNil(unknown, "a pane the server does not host stays the app's")
    }

    func testWithoutTheFeatureTheAppsStoreAnswers() throws {
        let coordinator = makeCoordinator(models: [])
        let paneID = UUID()
        _ = coordinator.topicStore.setGroupBinding(chatID: "oc_app", chatName: "App", paneID: paneID)
        coordinator.noteServerGroups(status(groups: [ServerFeishuGroupBindingDTO(chat_id: "oc_x", chat_name: nil, block_id: "block:x")]))
        XCTAssertTrue(coordinator.serverGroupBindings.isEmpty, "no server: nothing taken")
        XCTAssertEqual(coordinator.groupBinding(forPane: paneID)?.chatID, "oc_app")
    }

    func testRestoringSessionsOnServerMigratesFlatGroupBindingsAcrossTabsSplitsAndFloatingPanes() throws {
        let oldFirstID = UUID()
        let oldSplitID = UUID()
        let oldSecondID = UUID()
        let oldFloatingID = UUID()
        let boundAt = "2026-12-20T08:00:00Z"

        let client = try startServer { dir in
            let topics: [String: Any] = [
                "format": "fugue-feishu-topics-v1",
                "groupBindings": [
                    "oc_first": [
                        "chatID": "oc_first",
                        "chatName": "First Group",
                        "blockID": "block:\(oldFirstID.uuidString)",
                        "boundAt": boundAt,
                        "observedSessionName": "first-obs",
                        "expectedChatName": "First Group",
                        "autoRenameStopped": true
                    ],
                    "oc_split": [
                        "chatID": "oc_split",
                        "chatName": "Split Group",
                        "blockID": "block:\(oldSplitID.uuidString)",
                        "boundAt": boundAt,
                        "observedSessionName": "split-obs",
                        "expectedChatName": "Split Group",
                        "autoRenameStopped": false
                    ],
                    "oc_second": [
                        "chatID": "oc_second",
                        "chatName": "Second Group",
                        "blockID": "block:\(oldSecondID.uuidString)",
                        "boundAt": boundAt
                    ],
                    "oc_floating": [
                        "chatID": "oc_floating",
                        "chatName": "Floating Group",
                        "blockID": "block:\(oldFloatingID.uuidString)",
                        "boundAt": boundAt
                    ]
                ]
            ]
            let data = try JSONSerialization.data(withJSONObject: topics, options: [.prettyPrinted])
            try data.write(to: dir.appendingPathComponent("feishu-topics.json"))
        }
        defer { client.disconnect() }

        typealias S = SessionRestoreSnapshot
        let record = S.Session(
            name: "work",
            cwd: "/tmp",
            tabs: [
                S.Tab(
                    label: "first",
                    layout: .split(
                        axis: .columns,
                        ratio: 0.5,
                        first: .pane(S.Pane(cwd: "/tmp", label: "left", previousPaneID: oldFirstID)),
                        second: .pane(S.Pane(cwd: "/tmp", label: "right", previousPaneID: oldSplitID))
                    ),
                    floating: [],
                    focusedPane: 0
                ),
                S.Tab(
                    label: "second",
                    layout: .pane(S.Pane(cwd: "/tmp", label: "tab2", previousPaneID: oldSecondID)),
                    floating: [
                        S.Floating(
                            layout: .pane(S.Pane(cwd: "/tmp", label: "float", previousPaneID: oldFloatingID)),
                            frame: .init(NSRect(x: 0.1, y: 0.1, width: 0.5, height: 0.5)),
                            minimized: false
                        )
                    ],
                    focusedPane: 0
                )
            ],
            selectedTab: 0
        )

        let firstRestoredFrom = AppDelegate.firstPane(in: record.tabs.first?.layout)?.previousPaneID.map { "block:\($0.uuidString)" }
        XCTAssertEqual(firstRestoredFrom, "block:\(oldFirstID.uuidString)")
        let dto = try client.createSession(
            label: record.name, cwd: "/tmp", command: ["/bin/sh"], cols: 80, rows: 24,
            restored: true, restoredFromBlockID: firstRestoredFrom
        )
        let model = WorkspaceModel(
            cwd: "/tmp", defaults: defaults, startShell: false,
            sessionStore: WorkspaceSessionStore(), controlID: dto.uuid, serverClient: client
        )
        model.terminalSession.startupCommand = "/bin/sh"
        model.attachToServerSession(dto, client: client)
        models.append(model)

        XCTAssertEqual(model.restoreOnServer(record), 3)
        let firstTabPanes = model.tabs[0].layout.panes.compactMap { model.panes[$0] }
        XCTAssertEqual(firstTabPanes.count, 2)
        let firstBlockID = try XCTUnwrap(firstTabPanes[0].serverBlockID)
        let splitBlockID = try XCTUnwrap(firstTabPanes[1].serverBlockID)
        let secondBlockID = try XCTUnwrap(model.tabs[1].layout.panes.first.flatMap { model.panes[$0]?.serverBlockID })
        let floatingBlockID = try XCTUnwrap(model.tabs[2].layout.panes.first.flatMap { model.panes[$0]?.serverBlockID })

        let groups = Dictionary(
            uniqueKeysWithValues: (try client.feishuStatus().group_bindings ?? []).map { ($0.chat_id, $0.block_id) }
        )
        XCTAssertEqual(groups["oc_first"], firstBlockID)
        XCTAssertEqual(groups["oc_split"], splitBlockID)
        XCTAssertEqual(groups["oc_second"], secondBlockID)
        XCTAssertEqual(groups["oc_floating"], floatingBlockID)

        // Older servers without `feishu_groups.rebind.v1` simply ignore `restored_from_block_id`.
        client.setFeaturesForTesting([])
        let compatBlock = try client.newWindow(
            sessionID: dto.session_id, cwd: "/tmp", command: ["/bin/sh"],
            restored: true, restoredFromBlockID: "block:\(UUID().uuidString)"
        )
        XCTAssertFalse(compatBlock.block_id.isEmpty)
    }

    func testExternalServerGroupBindUpdatesAppAndStaleLocalBindingNeverUnbindsLiveTab() async throws {
        let oldPaneID = UUID()
        let chatID = "oc_ext_team"
        let client = try startServer { dir in
            let topics: [String: Any] = [
                "format": "fugue-feishu-topics-v1",
                "groupBindings": [
                    chatID: [
                        "chatID": chatID,
                        "chatName": "External Group",
                        "blockID": "block:\(oldPaneID.uuidString)",
                        "boundAt": "2026-12-20T08:00:00Z"
                    ]
                ]
            ]
            try JSONSerialization.data(withJSONObject: topics).write(to: dir.appendingPathComponent("feishu-topics.json"))
        }
        defer { client.disconnect() }

        // Restore onto the server so the server holds an authoritative binding for `pane`.
        let session = try client.createSession(
            label: "work", cwd: "/tmp", command: ["/bin/cat"], cols: 80, rows: 24,
            restored: true, restoredFromBlockID: "block:\(oldPaneID.uuidString)"
        )
        let model = WorkspaceModel(
            cwd: "/tmp", defaults: defaults, startShell: false,
            sessionStore: WorkspaceSessionStore(), controlID: session.uuid, serverClient: client
        )
        model.attachToServerSession(session, client: client)
        models.append(model)
        let pane = try XCTUnwrap(model.focusedPane)
        let blockID = try XCTUnwrap(pane.serverBlockID)

        let messaging = MockFeishuMessaging()
        let coordinator = makeCoordinator(models: [model], messaging: messaging)
        // Put a stale pre-reboot binding in the app's own local store for the same chat.
        _ = coordinator.topicStore.setGroupBinding(chatID: chatID, chatName: "Stale Group", paneID: UUID())

        FugueServerRuntime.shared = client
        // App refreshes server group bindings when settings.changed announces `feishu_routes`.
        coordinator.serverSettingsDidChange(
            ServerSettingsChange(area: ServerSettingsChange.feishuRoutes, revision: 1),
            client: client
        )
        let synced = await poll(until: 5) {
            coordinator.groupBinding(forPane: pane.id)?.chatID == chatID
        }
        XCTAssertTrue(synced, "app must learn server group binding changes via settings.changed")
        XCTAssertEqual(coordinator.serverGroupBinding(forChat: chatID, client: client)?.paneID, pane.id)
        XCTAssertEqual(coordinator.serverGroupBindings.first { $0.chat_id == chatID }?.block_id, blockID)

        // Even if the app receives an inbound message for a chat whose server binding points at
        // another (unopened) block, it must never fall back to stale local topicStore state to
        // post "Terminal Tab Closed" or unbind the group.
        coordinator.noteServerGroups(status(groups: [
            ServerFeishuGroupBindingDTO(chat_id: chatID, chat_name: "External Group", block_id: "block:\(UUID().uuidString)")
        ]))
        let msg = FeishuInboundMessage(
            eventID: "ev_stale_guard",
            messageID: "om_stale_guard",
            rootID: nil,
            parentID: nil,
            chatID: chatID,
            chatType: "group",
            senderOpenID: Self.preferences.ownerOpenID,
            text: "still alive"
        )
        _ = await coordinator.handleInboundEvent(.message(msg))
        let sentText = (
            messaging.postedCards.map(\.data)
            + messaging.repliedCards.map(\.data)
            + messaging.patchedCards.map(\.data)
        )
            .map { String(decoding: $0, as: UTF8.self) }
            .joined(separator: "\n")
            + messaging.repliedTexts.map(\.text).joined(separator: "\n")
        XCTAssertFalse(sentText.contains("Terminal Tab Closed"), "app must never post false Terminal Tab Closed in server mode: \(sentText)")
        XCTAssertNotNil(coordinator.topicStore.groupBinding(forChat: chatID), "stale local store must not be mutated into an unbind")
    }

    func testServerModeMentionRequiredNoticePostsOncePerBindingEvenWithoutBoundAtFromOlderServer() async throws {
        let chatID = "oc_srv_multibot"
        let client = try startServer()
        defer { client.disconnect() }

        let session = try client.createSession(label: "work", cwd: "/tmp", command: ["/bin/cat"], cols: 80, rows: 24)
        let model = WorkspaceModel(
            cwd: "/tmp", defaults: defaults, startShell: false,
            sessionStore: WorkspaceSessionStore(), controlID: session.uuid, serverClient: client
        )
        model.attachToServerSession(session, client: client)
        models.append(model)
        let pane1 = try XCTUnwrap(model.focusedPane)
        let block1 = try XCTUnwrap(pane1.serverBlockID)

        let secondWindow = try client.newWindow(sessionID: session.session_id, cwd: "/tmp", command: ["/bin/cat"])
        model.attachToServerSession(try client.fetchState().sessions.first { $0.session_id == session.session_id } ?? session, client: client)
        let block2 = secondWindow.block_id

        let messaging = MockFeishuMessaging()
        messaging.chatBotsByChat[chatID] = [
            FeishuChatBot(openID: "ou_bot_fugue", name: "Fugue"),
            FeishuChatBot(openID: "ou_other_bot", name: "Helper"),
        ]
        let coordinator = makeCoordinator(models: [model], enabled: true, messaging: messaging)
        coordinator.botOpenID = "ou_bot_fugue"
        coordinator.botDisplayName = "Fugue"
        coordinator.updatePreferences {
            $0.allowInboundControl = true
            $0.groupSessionLayout = .flat
            $0.groupMentionFree = true
        }

        FugueServerRuntime.shared = client
        // Simulate an older server (e.g. 5d29701) that omits `bound_at_ms` and forwards unmentioned
        // multi-bot group messages to the App.
        coordinator.noteServerGroups(status(groups: [
            ServerFeishuGroupBindingDTO(chat_id: chatID, chat_name: "Multi-Bot Team", block_id: block1)
        ]))
        let firstLookup = try XCTUnwrap(coordinator.serverGroupBinding(forChat: chatID, client: client))
        try await Task.sleep(nanoseconds: 10_000_000)
        let secondLookup = try XCTUnwrap(coordinator.serverGroupBinding(forChat: chatID, client: client))
        XCTAssertEqual(firstLookup.boundAt, secondLookup.boundAt, "serverGroupBinding boundAt must stay stable across lookups")

        func plainGroupMsg(_ id: String, _ text: String) -> FeishuInboundMessage {
            FeishuInboundMessage(
                eventID: "ev_\(id)",
                messageID: "om_\(id)",
                rootID: nil,
                parentID: nil,
                chatID: chatID,
                chatType: "group",
                senderOpenID: Self.preferences.ownerOpenID,
                text: text
            )
        }

        func mentionRequiredCount() -> Int {
            messaging.quotedReplies.filter {
                String(decoding: $0.data, as: UTF8.self).contains("Mention Required")
            }.count
        }

        messaging.quotedReplies.removeAll()
        _ = await coordinator.handleInboundEvent(.message(plainGroupMsg("1", "hello first")))
        _ = await coordinator.handleInboundEvent(.message(plainGroupMsg("2", "hello second")))
        _ = await coordinator.handleInboundEvent(.message(plainGroupMsg("3", "hello third")))
        XCTAssertEqual(mentionRequiredCount(), 1, "server mode must post Mention Required at most once per binding")

        // Refreshing the same binding from the server must keep the dedupe key stable.
        coordinator.noteServerGroups(status(groups: [
            ServerFeishuGroupBindingDTO(chat_id: chatID, chat_name: "Multi-Bot Team", block_id: block1)
        ]))
        _ = await coordinator.handleInboundEvent(.message(plainGroupMsg("4", "hello after status refresh")))
        XCTAssertEqual(mentionRequiredCount(), 1, "status refresh for the same binding must not re-post Mention Required")

        // Rebinding to another tab allows one fresh Mention Required notice for the new binding.
        coordinator.noteServerGroups(status(groups: [
            ServerFeishuGroupBindingDTO(chat_id: chatID, chat_name: "Multi-Bot Team", block_id: block2)
        ]))
        messaging.quotedReplies.removeAll()
        _ = await coordinator.handleInboundEvent(.message(plainGroupMsg("5", "hello new tab 1")))
        _ = await coordinator.handleInboundEvent(.message(plainGroupMsg("6", "hello new tab 2")))
        XCTAssertEqual(mentionRequiredCount(), 1, "rebind to a new tab must notify once and not spam")

        // Unbinding and rebinding to the same tab also resets the notice cleanly.
        coordinator.noteServerGroups(status(groups: []))
        coordinator.noteServerGroups(status(groups: [
            ServerFeishuGroupBindingDTO(chat_id: chatID, chat_name: "Multi-Bot Team", block_id: block2)
        ]))
        messaging.quotedReplies.removeAll()
        _ = await coordinator.handleInboundEvent(.message(plainGroupMsg("7", "hello after unbind rebind 1")))
        _ = await coordinator.handleInboundEvent(.message(plainGroupMsg("8", "hello after unbind rebind 2")))
        XCTAssertEqual(mentionRequiredCount(), 1, "unbind + rebind to the same tab must notify once again")
    }
}
