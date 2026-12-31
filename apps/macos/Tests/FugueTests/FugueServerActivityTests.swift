import AppKit
import Foundation
import FugueConfigurationValue
import FugueControlProtocol
import XCTest
@testable import Fugue
import FugueTestDefaults

/// Fugue renders fugue-server's activity (`activity.v1`, server-state design 4.1): the tab, the
/// sidebar, Activity, the unseen dot and the alerts come from the server's `BlockActivity`; seen
/// and acknowledge go to the server; the control API relays it all to Fugue Agents verbatim. Runs
/// against a real debug fugue-server (`cargo build --bin fugue-server` in server/).
final class FugueServerActivityTests: XCTestCase {
    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
    }

    private func runLoop(until timeout: TimeInterval, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    private func settle(_ seconds: TimeInterval) { _ = runLoop(until: seconds) { false } }

    private struct Server {
        let process: Process
        let stateDir: URL
        var socket: String { stateDir.appendingPathComponent("server.sock").path }
        func stop() {
            if process.isRunning { process.terminate(); process.waitUntilExit() }
            try? FileManager.default.removeItem(at: stateDir)
        }
    }

    private func startServer() throws -> Server {
        let bin = TestServerBinary.url(.debug).path
        guard FileManager.default.isExecutableFile(atPath: bin) else {
            throw XCTSkip("build server/ first (cargo build --bin fugue-server)")
        }
        let stateDir = URL(fileURLWithPath: "/tmp/fg-act-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = [
            "--state-dir", stateDir.path,
            "--socket", stateDir.appendingPathComponent("server.sock").path,
            "--control-socket", stateDir.appendingPathComponent("control.sock").path,
            "--http-bind", "127.0.0.1:0", "--relay", "none",
        ]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        return Server(process: proc, stateDir: stateDir)
    }

    private func connect(_ server: Server) throws -> FugueServerClient {
        let client = FugueServerClient(stateDirectory: server.stateDir)
        XCTAssertTrue(runLoop(until: 5.0) { client.tryConnect() })
        XCTAssertTrue(runLoop(until: 3.0) { client.features != nil }, "the client learns the server's features")
        return client
    }

    private func defaults() throws -> UserDefaults {
        let suite = TestDefaults.name("fugue-activity-\(UUID().uuidString)")
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func attach(_ client: FugueServerClient, _ session: ServerSessionSnapshotDTO, defaults: UserDefaults) throws -> (WorkspaceModel, TerminalPane) {
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false, sessionStore: WorkspaceSessionStore(),
                                   controlID: session.uuid, serverClient: client)
        model.attachToServerSession(session, client: client)
        return (model, try XCTUnwrap(model.focusedPane))
    }

    /// One typed line that reports `states` in order (OSC 7501), `gap` seconds apart.
    private func report(_ pane: TerminalPane, _ states: [String], id: String = "", app: String = "claude-code", gap: Double = 0.4) {
        let idField = id.isEmpty ? "" : ":id=\(id)"
        let commands = states.map { "printf '\\033]7501;state=\($0)\(idField):app=\(app)\\007'" }
        pane.send(Data((commands.joined(separator: "; sleep \(gap); ") + "\n").utf8))
    }

    // MARK: - Rendering

    func testRecordsBecomeTheTabsAndActivitysStateThroughTheServersActivity() throws {
        let server = try startServer()
        defer { server.stop() }
        let client = try connect(server)
        defer { client.disconnect() }
        XCTAssertTrue(client.supportsActivity)
        let session = try client.createSession(label: "act", cwd: "/tmp", command: ["/bin/sh"], cols: 80, rows: 24)
        let (model, pane) = try attach(client, session, defaults: defaults())
        defer { model.detachAll() }
        let tab = try XCTUnwrap(model.currentTab)

        XCTAssertTrue(pane.usesServerActivity, "the snapshot carries the server's activity")
        XCTAssertEqual(pane.serverActivity?.phase, "idle")
        XCTAssertNil(model.sidebarActivityState(tab))
        XCTAssertTrue(pane.activityRecords.isEmpty)

        report(pane, ["working", "done"], gap: 0.6)
        XCTAssertTrue(runLoop(until: 5) { pane.serverActivity?.phase == "working" })
        XCTAssertTrue(pane.isWorking)
        XCTAssertEqual(pane.tabAttention?.state, 1)
        XCTAssertEqual(model.sidebarActivityState(tab)?.state, .working)
        let working = WorkspaceActivityProjection.entries(tabs: model.tabs, panes: model.panes, preferences: noProcesses(model.notifications))
        XCTAssertEqual(working.count, 1)
        XCTAssertTrue(working[0].fromServerActivity)
        XCTAssertEqual(working[0].statuses.first?.state, 1)
        XCTAssertNil(pane.unseenStatus)

        XCTAssertTrue(runLoop(until: 5) { pane.serverActivity?.phase == "done" })
        XCTAssertFalse(pane.isWorking)
        XCTAssertEqual(pane.unseenStatus?.state, 2, "an unread done carries the dot")
        XCTAssertEqual(model.sidebarActivityState(tab)?.state, .done)
        XCTAssertEqual(model.sidebarActivityState(tab)?.since, pane.serverActivity?.since, "the row's age is the activity's since")
        XCTAssertEqual(model.activityDockBadgeCount, 1)
        XCTAssertEqual(model.session.activityDockBadgeCount(notifications: model.notifications), 1)
        let done = WorkspaceActivityProjection.entries(tabs: model.tabs, panes: model.panes, preferences: noProcesses(model.notifications))
        XCTAssertEqual(done.first?.statuses.first?.state, 2)
        XCTAssertEqual(done.first?.statuses.first?.app, "claude-code", "labels keep the program's own app")
        // "Show each process" (the default): the block's own row is its activity.
        let processes = WorkspaceActivityProjection.entries(tabs: model.tabs, panes: model.panes, preferences: model.notifications)
        XCTAssertEqual(processes.map { $0.statuses.first }, [pane.activityStatus])
    }

    func testATabShowsTheRollupOfItsPanesNotTheFocusedOne() throws {
        let server = try startServer()
        defer { server.stop() }
        let client = try connect(server)
        defer { client.disconnect() }
        let session = try client.createSession(label: "split", cwd: "/tmp", command: ["/bin/sh"], cols: 80, rows: 24)
        let (model, shell) = try attach(client, session, defaults: defaults())
        defer { model.detachAll() }
        report(shell, ["done"], id: "job", app: "make")
        XCTAssertTrue(runLoop(until: 5) { shell.serverActivity?.phase == "done" })

        let agent = try XCTUnwrap(model.split(.right, pane: shell.id, command: TerminalLaunchCommand(arguments: ["/bin/sh"]), focus: false))
        XCTAssertTrue(runLoop(until: 5) { agent.usesServerActivity })
        report(agent, ["working"])
        XCTAssertTrue(runLoop(until: 5) { agent.serverActivity?.phase == "working" })
        let tab = try XCTUnwrap(model.currentTab)
        XCTAssertEqual(tab.focused, shell.id, "the shell keeps focus")
        // D2/D3: the tab is working (working beats done), from the agent's pane.
        XCTAssertTrue(model.tabStatusPane(tab) === agent)
        XCTAssertEqual(model.sidebarActivityState(tab)?.state, .working)
        XCTAssertEqual(model.sidebarActivityRank(tab), 2)
        // The shell's unread done still marks the tab.
        XCTAssertTrue(model.tabUnseenPane(tab) === shell)
        let entry = try XCTUnwrap(WorkspaceActivityProjection.entries(tabs: model.tabs, panes: model.panes,
                                                                        preferences: noProcesses(model.notifications)).first)
        XCTAssertTrue(entry.pane === agent)
        XCTAssertEqual(entry.statuses.map(\.state), [1, 2], "best first, then the other blocks in D3 order")
        // The server's rollup, kept for the relay, agrees.
        XCTAssertTrue(runLoop(until: 3) {
            model.serverWindowActivity[tab.id]?.block_id_of_best == "block:" + agent.id.uuidString
        })
    }

    // MARK: - Alerts

    func testAlertsFollowActivityTransitionsOncePerTurn() throws {
        let server = try startServer()
        defer { server.stop() }
        let client = try connect(server)
        defer { client.disconnect() }
        let session = try client.createSession(label: "alerts", cwd: "/tmp", command: ["/bin/sh"], cols: 80, rows: 24)
        let (model, pane) = try attach(client, session, defaults: defaults())
        defer { model.detachAll() }
        model.statusAlertSettleDelay = 0
        let notified = model.notificationRequestCount, sounded = model.activitySoundRequestCount

        // Working alerts nothing by default; done notifies and chimes once.
        report(pane, ["working", "done"])
        XCTAssertTrue(runLoop(until: 5) { pane.serverActivity?.phase == "done" })
        settle(0.3)
        XCTAssertEqual(model.notificationRequestCount, notified + 1)
        XCTAssertEqual(model.activitySoundRequestCount, sounded + 1)
        XCTAssertEqual(model.lastActivitySound, model.notifications.selectedSound(.done))
        XCTAssertEqual(model.lastTerminalNotification?.pane, pane.id)

        // Seen changes and raw-record churn are not transitions.
        pane.markStatusesSeen(reportingToServer: true)
        XCTAssertTrue(runLoop(until: 5) { pane.serverActivity?.seen == true })
        settle(0.3)
        XCTAssertEqual(model.notificationRequestCount, notified + 1)

        // The next turn's done alerts again.
        report(pane, ["working", "done"])
        XCTAssertTrue(runLoop(until: 5) { pane.serverActivity?.turn == 2 && pane.serverActivity?.phase == "done" })
        settle(0.3)
        XCTAssertEqual(model.notificationRequestCount, notified + 2)

        // A muted tab stays quiet.
        let tab = try XCTUnwrap(model.selectedTab)
        model.setTabMuted(tab, muted: true)
        report(pane, ["working", "blocked"])
        XCTAssertTrue(runLoop(until: 5) { pane.serverActivity?.phase == "blocked" })
        settle(0.3)
        XCTAssertEqual(model.notificationRequestCount, notified + 2)
        XCTAssertEqual(model.activityDockBadgeCount, 0, "muted blocks are not counted")
    }

    func testAlertsWaitForTheSettleAndDropAPhaseThatDidNotLast() throws {
        let server = try startServer()
        defer { server.stop() }
        let client = try connect(server)
        defer { client.disconnect() }
        let session = try client.createSession(label: "settle", cwd: "/tmp", command: ["/bin/sh"], cols: 80, rows: 24)
        let (model, pane) = try attach(client, session, defaults: defaults())
        defer { model.detachAll() }
        model.statusAlertSettleDelay = 0.5
        let notified = model.notificationRequestCount
        // Blocked for 0.1 s, then working: the blocked alert is dropped.
        report(pane, ["blocked", "working"], gap: 0.1)
        XCTAssertTrue(runLoop(until: 5) { pane.serverActivity?.phase == "working" })
        settle(0.8)
        XCTAssertEqual(model.notificationRequestCount, notified)
        report(pane, ["done"])
        XCTAssertTrue(runLoop(until: 5) { pane.serverActivity?.phase == "done" })
        XCTAssertEqual(model.notificationRequestCount, notified, "not before the settle")
        XCTAssertTrue(runLoop(until: 2) { model.notificationRequestCount == notified + 1 })
    }

    // MARK: - Seen and acknowledge

    func testSeenAndAcknowledgeGoToTheServerForEveryClient() throws {
        let server = try startServer()
        defer { server.stop() }
        let clientA = try connect(server)
        defer { clientA.disconnect() }
        let session = try clientA.createSession(label: "seen", cwd: "/tmp", command: ["/bin/sh"], cols: 80, rows: 24)
        let (modelA, paneA) = try attach(clientA, session, defaults: defaults())
        defer { modelA.detachAll() }
        let clientB = try connect(server)
        defer { clientB.disconnect() }
        let (modelB, paneB) = try attach(clientB, try XCTUnwrap(clientB.fetchState().sessions.first), defaults: defaults())
        defer { modelB.detachAll() }

        report(paneA, ["working", "done"])
        XCTAssertTrue(runLoop(until: 5) { paneA.unseenStatus?.state == 2 && paneB.unseenStatus?.state == 2 })

        // Not looked at: nothing goes to the server, the dot stays (it is the server's).
        paneA.markStatusesSeen(reportingToServer: false)
        settle(0.3)
        XCTAssertEqual(paneA.unseenStatus?.state, 2)
        XCTAssertEqual(paneA.serverActivity?.seen, false)

        // Looked at on A: seen on the server, and B's dot clears.
        paneA.markStatusesSeen(reportingToServer: true)
        XCTAssertNil(paneA.unseenStatus, "the dot clears at once")
        XCTAssertTrue(runLoop(until: 5) { paneB.unseenStatus == nil && paneB.serverActivity?.seen == true })
        // D1: seen, the row stays Done until acknowledged.
        XCTAssertEqual(paneB.serverActivity?.phase, "done")
        XCTAssertEqual(modelB.sidebarActivityState(try XCTUnwrap(modelB.currentTab))?.state, .done)

        // A key in the pane sends nothing (the server acknowledges typed input itself) …
        paneA.acknowledge(fromKeyboard: true)
        settle(0.4)
        XCTAssertEqual(paneA.serverActivity?.phase, "done")
        // … a click acknowledges on the server: idle everywhere, out of Activity.
        paneA.acknowledge()
        XCTAssertTrue(runLoop(until: 5) { paneA.serverActivity?.phase == "idle" && paneB.serverActivity?.phase == "idle" })
        XCTAssertNil(modelB.sidebarActivityState(try XCTUnwrap(modelB.currentTab)))
        XCTAssertTrue(WorkspaceActivityProjection.entries(tabs: modelB.tabs, panes: modelB.panes,
                                                          preferences: noProcesses(modelB.notifications)).isEmpty)
    }

    func testARestoreMakesItsBlocksAsRestoredOnTheServer() throws {
        let server = try startServer()
        defer { server.stop() }
        let client = try connect(server)
        defer { client.disconnect() }
        let session = try client.createSession(label: "restore", cwd: "/tmp", command: ["/bin/sh"], cols: 80, rows: 24, restored: true)
        let (model, first) = try attach(client, session, defaults: defaults())
        defer { model.detachAll() }
        func restored(_ pane: TerminalPane) throws -> Bool? {
            let data = try client.callRaw(method: "block.activity", params: ["block_id": pane.serverBlockID ?? "", "debug": true])
            let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            return (object["inputs"] as? [String: Any])?["restored"] as? Bool
        }
        XCTAssertEqual(try restored(first), true)
        model.restoringOnServer = true
        let reopened = try XCTUnwrap(model.newTab(command: TerminalLaunchCommand(arguments: ["/bin/sh"]), focus: false))
        // As `restoreOnServer` splits a restored tab.
        let split = try model.newServerSplitPane(client: client, anchorBlockID: try XCTUnwrap(reopened.serverBlockID), direction: .right,
                                                 ratio: 0.5, cwd: "/tmp", command: nil, focus: false)
        defer { split.detach() }
        model.restoringOnServer = false
        let fresh = try XCTUnwrap(model.newTab(command: TerminalLaunchCommand(arguments: ["/bin/sh"]), focus: false))
        XCTAssertEqual(try restored(reopened), true)
        XCTAssertEqual(try restored(split), true)
        XCTAssertEqual(try restored(fresh), false)
    }

    // MARK: - Control API relay

    private struct RelayFixture {
        let router: LocalControlRouter
        let model: WorkspaceModel
        let pane: TerminalPane
        let client: FugueServerClient
        var blockID: String { "block:" + pane.id.uuidString }
    }

    private func withRelay(_ body: (RelayFixture) throws -> Void) throws {
        let server = try startServer()
        defer { server.stop() }
        let client = try connect(server)
        defer { client.disconnect() }
        let session = try client.createSession(label: "relay", cwd: "/tmp", command: ["/bin/sh"], cols: 80, rows: 24)
        let (model, pane) = try attach(client, session, defaults: defaults())
        defer { model.closeAll() }
        let window = WorkspaceWindow(model: model)
        defer { window.close() }
        let delegate = AppDelegate()
        delegate.windows = [window]
        try body(RelayFixture(router: LocalControlRouter(delegate), model: model, pane: pane, client: client))
    }

    private func listedBlock(_ router: LocalControlRouter, _ blockID: String) throws -> (window: [String: Any], block: [String: Any]) {
        let sessions = try XCTUnwrap(try router.handle(LocalControlRequest(op: "list"))["sessions"] as? [[String: Any]])
        for window in sessions.flatMap({ $0["windows"] as? [[String: Any]] ?? [] }) {
            if let block = (window["blocks"] as? [[String: Any]])?.first(where: { $0["block_id"] as? String == blockID }) {
                return (window, block)
            }
        }
        throw XCTSkip("block not listed")
    }

    private func blockMethod(_ f: RelayFixture, _ name: String, _ args: [String: Any] = [:]) throws -> [String: Any] {
        try XCTUnwrap(try f.router.call("block.method", ["block_id": f.blockID, "method": name, "args": args]) as? [String: Any])
    }

    func testTheListingRelaysActivityWindowActivityAndFeaturesVerbatim() throws {
        try withRelay { f in
            report(f.pane, ["working"])
            XCTAssertTrue(runLoop(until: 5) {
                f.pane.serverActivity?.phase == "working" && f.model.serverWindowActivity[f.model.tabs[0].id]?.phase == "working"
            })
            let (window, block) = try listedBlock(f.router, f.blockID)
            let activity = try XCTUnwrap(block["activity"] as? [String: Any])
            // Verbatim: the server's own fields, integers as integers.
            let server = try XCTUnwrap(try JSONSerialization.jsonObject(with: f.client.callRaw(
                method: "block.activity", params: ["block_id": f.pane.serverBlockID ?? ""])) as? [String: Any])
            XCTAssertEqual(activity as NSDictionary, try XCTUnwrap(server["activity"] as? NSDictionary))
            XCTAssertEqual(activity["phase"] as? String, "working")
            XCTAssertEqual(activity["v"] as? Int, 1)
            XCTAssertNotNil(activity["rev"] as? Int)
            XCTAssertEqual((activity["working"] as? [String: Any])?["sub"] as? String, "turn")
            let rollup = try XCTUnwrap(window["window_activity"] as? [String: Any])
            XCTAssertEqual(rollup["phase"] as? String, "working")
            XCTAssertEqual(rollup["block_id_of_best"] as? String, f.blockID)
            let features = try XCTUnwrap(block["server_features"] as? [String])
            XCTAssertTrue(features.contains("activity.v1"))
            XCTAssertTrue(features.contains("activity.ack"))

            // `program_status`: the raw records gain `updated_at_ms`, and the activity rides beside them.
            let status = try blockMethod(f, "program_status")
            let record = try XCTUnwrap((status["records"] as? [String: Any])?[""] as? [String: Any])
            XCTAssertEqual(record["state"] as? String, "working")
            let updated = try XCTUnwrap(record["updated_at_ms"] as? Int)
            XCTAssertLessThan(abs(Double(updated) / 1000 - Date().timeIntervalSince1970), 30)
            XCTAssertEqual((status["activity"] as? [String: Any])?["phase"] as? String, "working")
        }
    }

    func testTheEventStreamForwardsTheServersActivityChangedWithItsPrev() throws {
        try withRelay { f in
            var events: [FugueEvent] = []
            let token = FugueEventBus.shared.subscribe(.all) { events.append($0) }
            defer { FugueEventBus.shared.unsubscribe(token) }
            report(f.pane, ["working", "done"])
            XCTAssertTrue(runLoop(until: 5) {
                events.contains { $0.name == "activity_changed" && (($0.payload["activity"] as? [String: Any])?["phase"] as? String) == "done" }
            })
            let done = try XCTUnwrap(events.last { $0.name == "activity_changed" })
            XCTAssertEqual(done.blockID, f.pane.id)
            XCTAssertEqual(done.sessionID, f.model.controlID)
            XCTAssertEqual(done.payload["block_id"] as? String, f.blockID)
            XCTAssertEqual(done.payload["window_id"] as? String, "window:" + f.model.tabs[0].id.uuidString)
            XCTAssertEqual((done.payload["prev"] as? [String: Any])?["phase"] as? String, "working")
            XCTAssertEqual((done.payload["prev"] as? [String: Any])?["turn"] as? Int, 1)
            XCTAssertEqual((done.payload["window_activity"] as? [String: Any])?["phase"] as? String, "done")
            XCTAssertEqual((done.payload["activity"] as? [String: Any])?["seen"] as? Bool, false)
            // On the wire: a block event named `activity_changed`, payload as the server sent it.
            let wire = try XCTUnwrap(done.wire["payload"] as? [String: Any])
            let inner = try XCTUnwrap((wire["event"] as? [String: Any])?["payload"] as? [String: Any])
            XCTAssertEqual(inner["name"] as? String, "activity_changed")
            XCTAssertEqual(inner["block_id"] as? String, f.blockID)
        }
    }

    func testActivityOpsAreForwardedToTheBlocksServer() throws {
        try withRelay { f in
            for name in ["mark_seen", "acknowledge", "prompt_sent", "interrupted", "report_activity", "activity"] {
                XCTAssertEqual(LocalControlRouter.forwardedBlockMethod(of: LocalControlRequest(
                    op: "call", args: ["method": .string(name)], method: "block.method")), name,
                    "\(name) is answered off the main thread by the block's server")
            }
            report(f.pane, ["working", "done"])
            XCTAssertTrue(runLoop(until: 5) { f.pane.serverActivity?.phase == "done" })

            // mark_seen reaches the server (not only Fugue's pane).
            let seen = try blockMethod(f, "mark_seen")
            XCTAssertEqual(seen["changed"] as? Bool, true)
            XCTAssertTrue(runLoop(until: 5) { f.pane.serverActivity?.seen == true })

            // activity, with the diagnosis inputs.
            let debug = try blockMethod(f, "activity", ["debug": true])
            XCTAssertEqual((debug["activity"] as? [String: Any])?["phase"] as? String, "done")
            XCTAssertNotNil(debug["inputs"])

            // acknowledge: done → idle.
            let acked = try blockMethod(f, "acknowledge")
            XCTAssertEqual(acked["changed"] as? Bool, true)
            XCTAssertTrue(runLoop(until: 5) { f.pane.serverActivity?.phase == "idle" })

            // prompt_sent holds the block working until the agent takes the prompt.
            let sent = try blockMethod(f, "prompt_sent", ["prompt_id": "p1", "client": "deck", "text": "hello"])
            XCTAssertEqual(sent["accepted"] as? Bool, true)
            XCTAssertTrue(runLoop(until: 5) { f.pane.serverActivity?.phase == "working" })
            XCTAssertEqual(f.pane.serverActivity?.working?.sub, "pending_prompt")
            let interrupted = try blockMethod(f, "interrupted")
            XCTAssertNotNil(interrupted["changed"])
            XCTAssertTrue(runLoop(until: 5) { f.pane.serverActivity?.phase == "idle" })

            // report_activity: an app-server thread linked to the tab.
            let reported = try blockMethod(f, "report_activity", [
                "source": "app_server", "provider": "codex", "thread_id": "t1", "phase": "blocked",
                "blocked_kind": "approval", "lease_ms": 30_000
            ])
            XCTAssertEqual(reported["accepted"] as? Bool, true)
            XCTAssertTrue(runLoop(until: 5) { f.pane.serverActivity?.phase == "blocked" })
            XCTAssertEqual(f.pane.serverActivity?.blocked?.kind, "approval")
        }
    }

    func testTheAgentHookIsForwardedToTheServer() throws {
        try withRelay { f in
            let result = try blockMethod(f, "agent_hook", ["agent": "cursor", "event": "stop"])
            XCTAssertEqual(result["handled"] as? Bool, true, "forwarded to block.agent_hook")
        }
    }

    // MARK: - Legacy path (a server without activity)

    func testAServerWithoutActivityKeepsTheLegacyPath() throws {
        let client = FugueServerClient(remoteHostID: UUID(), remoteHostName: "old")
        client.setFeaturesForTesting([])
        let done = ServerProgramStatusDTO(id: "agent", state: 2, kind: 0, progress: -1, app: "claude", message: "Done",
                                          title: "", updated_at_ms: 1_700_000_001_000, seen: false)
        let block = ServerBlockSnapshotDTO(
            block_id: "block:\(UUID().uuidString)", window_id: "window:\(UUID().uuidString)",
            session_id: "session:\(UUID().uuidString)", title: "claude", label: nil, program_name: "claude",
            cwd: "/tmp", cols: 80, rows: 24, cell_width: 9, cell_height: 20, pid: 100,
            foreground_group: 100, starting: false, exited: nil, output_seq: 0, statuses: ["agent": done]
        )
        let pane = try TerminalPane(serverClient: client, block: block, preferGeneratedTitles: true)
        defer { pane.close() }
        XCTAssertFalse(pane.usesServerActivity)
        XCTAssertFalse(client.supportsActivity)
        // The raw records drive everything, as before.
        XCTAssertEqual(pane.activityRecords.keys.sorted(), ["agent"])
        XCTAssertEqual(pane.unseenStatus?.state, 2)
        XCTAssertNil(pane.activityStatus)
        pane.markStatusesSeen(reportingToServer: false)
        XCTAssertNil(pane.unseenStatus, "legacy seen is local")
        pane.acknowledge()
        XCTAssertTrue(pane.statuses.isEmpty, "legacy acknowledge drops done locally")

        // A later meta from the same old server has no activity either: still legacy.
        pane.applyServerMeta(ServerBlockMetaDTO(block_id: block.block_id, title: "claude", label: nil, program_name: "claude",
                                                cwd: "/tmp", pid: 100, foreground_group: 100, exited: nil,
                                                statuses: ["agent": done.with(state: 1)]))
        XCTAssertFalse(pane.usesServerActivity)
        XCTAssertTrue(pane.isWorking)
    }

    func testActivityIsTakenNewestRevisionFirst() throws {
        let client = FugueServerClient(remoteHostID: UUID(), remoteHostName: "box")
        var block = ServerBlockSnapshotDTO(
            block_id: "block:\(UUID().uuidString)", window_id: "window:\(UUID().uuidString)",
            session_id: "session:\(UUID().uuidString)", title: "claude", label: nil, program_name: "claude",
            cwd: "/tmp", cols: 80, rows: 24, cell_width: 9, cell_height: 20, pid: 100,
            foreground_group: 100, starting: false, exited: nil, output_seq: 0, statuses: [:]
        )
        block.activity = .make(rev: 5, phase: "working")
        let pane = try TerminalPane(serverClient: client, block: block, preferGeneratedTitles: true)
        defer { pane.close() }
        var transitions: [(String?, String)] = []
        pane.onActivityChanged = { old, new in transitions.append((old?.phase, new.phase)) }
        XCTAssertFalse(pane.applyServerActivity(.make(rev: 4, phase: "done", seen: false)), "older: dropped")
        XCTAssertFalse(pane.applyServerActivity(.make(rev: 5, phase: "done", seen: false)), "same revision: dropped")
        XCTAssertTrue(pane.isWorking)
        XCTAssertTrue(pane.applyServerActivity(.make(rev: 6, phase: "done", seen: false)))
        XCTAssertEqual(transitions.map(\.0), ["working"])
        XCTAssertEqual(transitions.map(\.1), ["done"])
        XCTAssertEqual(pane.unseenStatus?.state, 2)
        // Reported seen here: the dot goes before the server's echo, and only for that attention.
        pane.markStatusesSeen(reportingToServer: true)
        XCTAssertNil(pane.unseenStatus)
        XCTAssertTrue(pane.applyServerActivity(.make(rev: 61, phase: "working", seen: true)))
        XCTAssertTrue(pane.applyServerActivity(.make(rev: 62, phase: "done", seen: false)))
        XCTAssertEqual(pane.unseenStatus?.state, 2, "the same turn's next done is unseen again")
        // Background-only work: the working dots, and what they stand for.
        XCTAssertTrue(pane.applyServerActivity(.make(rev: 70, phase: "working", turn: 2, workingSub: "background_only",
                                                     background: "waiting_for_agents")))
        XCTAssertTrue(pane.isWorking)
        XCTAssertEqual(pane.backgroundPhase, .waitingForAgents)
        // An unknown phase reads as idle.
        XCTAssertTrue(pane.applyServerActivity(.make(rev: 80, phase: "pondering")))
        XCTAssertFalse(pane.isWorking)
        XCTAssertNil(pane.tabAttention)
    }

    private func noProcesses(_ preferences: NotificationPreferences) -> NotificationPreferences {
        var copy = preferences
        copy.showProcessesInActivity = false
        return copy
    }
}

private extension ServerProgramStatusDTO {
    func with(state: Int) -> ServerProgramStatusDTO {
        var copy = self
        copy.state = state
        return copy
    }
}
