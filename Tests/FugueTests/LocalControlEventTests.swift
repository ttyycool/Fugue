import AppKit
import CTerminal
import XCTest
import FugueControlProtocol
@testable import Fugue
import FugueTestDefaults

/// The app side of the automation surface: the event bus, the local API and
/// scripts and event streams over a real control socket. Fixtures run
/// /bin/sh or tail directly so no login shell starts.
final class LocalControlEventTests: XCTestCase {
    override func setUp() { super.setUp(); _ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited) }

    private func fixture() throws -> (AppDelegate, WorkspaceWindow, TerminalPane, LocalControlRouter) {
        let delegate = AppDelegate()
        let model = WorkspaceModel(cwd: "/tmp", defaults: TestDefaults.suite("fugue-events-" + UUID().uuidString)!, startShell: false, sessionStore: WorkspaceSessionStore())
        model.newTab(command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]))
        let pane = try XCTUnwrap(model.focusedPane)
        let window = WorkspaceWindow(model: model); delegate.windows = [window]
        return (delegate, window, pane, LocalControlRouter(delegate))
    }

    /// Runs the main run loop until `condition` holds.
    @discardableResult
    private func spin(_ timeout: TimeInterval = 60, _ message: String = "condition", until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail("Timed out waiting for " + message); return false }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return true
    }

    private final class Recorder {
        var events: [FugueEvent] = []
        func names() -> [String] { events.map { $0.name.map { "terminal." + $0 } ?? $0.type } }
        func first(_ name: String) -> FugueEvent? { events.first { ($0.name.map { "terminal." + $0 } ?? $0.type) == name } }
    }

    func testClosedPanesDoNotAccumulateEventObservations() throws {
        let (_, window, _, _) = try fixture()
        let bus = FugueEventBus.shared
        let model = window.model
        let before = bus.observedPaneCount
        for _ in 0..<40 {
            model.newTab(command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]))
            bus.attach(try XCTUnwrap(model.focusedPane), model: model)
            model.closePane()
        }
        XCTAssertLessThanOrEqual(bus.observedPaneCount, before)
    }

    func testWireShapesMatchReferenceAndScopesFilter() throws {
        let session = UUID(), block = UUID()
        let bell = FugueEvent.block("child_exited", session: session, block: block, ["exit_code": 2, "error": "exit status 2"])
        let wire = bell.wire
        XCTAssertEqual(wire["type"] as? String, "session_event")
        let payload = try XCTUnwrap(wire["payload"] as? [String: Any])
        XCTAssertEqual(payload["session_id"] as? String, "session:" + session.uuidString)
        let event = try XCTUnwrap(payload["event"] as? [String: Any])
        XCTAssertEqual(event["type"] as? String, "block_event")
        let inner = try XCTUnwrap(event["payload"] as? [String: Any])
        XCTAssertEqual(inner["block_id"] as? String, "block:" + block.uuidString)
        XCTAssertEqual(inner["creator_name"] as? String, "com.superlogical.terminal")
        XCTAssertEqual(inner["name"] as? String, "child_exited")
        XCTAssertEqual((inner["payload"] as? [String: Any])?["exit_code"] as? Int, 2)
        let line = try XCTUnwrap(bell.line)
        XCTAssertEqual(line.last, 10)
        XCTAssertEqual(line.filter { $0 == 10 }.count, 1, "one event per line")
        let created = FugueEvent.server("session_created", ["session": ["session_id": "session:" + session.uuidString, "label": "work"]], about: session)
        XCTAssertEqual(String(decoding: try XCTUnwrap(created.line), as: UTF8.self),
                       #"{"payload":{"session":{"label":"work","session_id":"session:"# + session.uuidString + #""}},"type":"session_created"}"# + "\n")
        let destroyed = FugueEvent.server("session_destroyed", ["session_id": "session:" + session.uuidString], about: session)
        XCTAssertTrue(FugueEventScope.server.matches(created))
        XCTAssertFalse(FugueEventScope.server.matches(bell))
        XCTAssertTrue(FugueEventScope.session(session).matches(bell))
        XCTAssertTrue(FugueEventScope.session(session).matches(destroyed), "a session stream hears its own destruction")
        XCTAssertFalse(FugueEventScope.session(UUID()).matches(bell))
        XCTAssertTrue(FugueEventScope.all.matches(bell) && FugueEventScope.all.matches(created))
        let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
        var sampleStatus = ProgramStatus(id: "a/b", state: 3, kind: 1, progress: 40, app: "deploy", message: "Approve?", title: "EU")
        sampleStatus.since = fixedDate
        let status = FugueEventBus.statusRecord(sampleStatus)
        XCTAssertEqual(status as NSDictionary, [
            "state": "blocked",
            "kind": "permission",
            "progress": 40,
            "app": "deploy",
            "msg": "Approve?",
            "title": "EU",
            "updated_at_ms": Int64(1_700_000_000_000),
        ])
    }

    func testAcknowledgeMarksServerStatusesSeenAndPreventsBounceBack() throws {
        let (_, window, pane, _) = try fixture(); defer { window.close() }
        let doneRecord = ServerProgramStatusDTO(
            id: "main",
            state: 2,
            kind: 0,
            progress: -1,
            app: "claude-code",
            message: "Finished",
            title: "Done",
            updated_at_ms: 1_700_000_100_000,
            seen: false
        )
        pane.applyServerStatuses(["main": doneRecord])
        XCTAssertEqual(pane.statuses["main"]?.state, 2)

        // User views / acknowledges the pane: clears done status and prevents identical server poll from reviving it.
        pane.acknowledge()
        XCTAssertNil(pane.statuses["main"])

        pane.applyServerStatuses(["main": doneRecord])
        XCTAssertNil(pane.statuses["main"], "same server status snapshot must not bounce back as unread")

        // A genuinely newer done report (updated_at_ms increased) must still appear.
        let newerRecord = ServerProgramStatusDTO(
            id: "main",
            state: 2,
            kind: 0,
            progress: -1,
            app: "claude-code",
            message: "Second turn done",
            title: "Done 2",
            updated_at_ms: 1_700_000_200_000,
            seen: false
        )
        pane.applyServerStatuses(["main": newerRecord])
        XCTAssertEqual(pane.statuses["main"]?.state, 2)
    }

    func testBusPublishesStructuralAndTerminalEvents() throws {
        let (delegate, window, pane, router) = try fixture(); defer { window.close() }
        let model = window.model, recorder = Recorder()
        let subscription = FugueEventBus.shared.subscribe(.all) { recorder.events.append($0) }
        defer { FugueEventBus.shared.unsubscribe(subscription) }
        let session = model.controlID

        _ = try model.setTabLabel(try XCTUnwrap(model.selectedTab), label: "build")
        spin(until: { recorder.first("session_view_changed") != nil })
        XCTAssertEqual(recorder.first("window_label_changed")?.payload["label"] as? String, "build")
        XCTAssertEqual(recorder.first("window_label_changed")?.sessionID, session)
        XCTAssertEqual(recorder.names().firstIndex(of: "window_label_changed")!, recorder.names().firstIndex(of: "session_view_changed")! - 1,
                       "label events precede session_view_changed")

        recorder.events = []
        let split = try XCTUnwrap(router.call("session.new_split", [
            "anchor_id": "block:" + pane.id.uuidString, "direction": "horizontal", "side": "after",
            "layout": ["block": ["options": ["command": ["/bin/sh", "-c", "exit 3"]]]],
        ]) as? [String: Any])
        let child = try XCTUnwrap((split["block_ids"] as? [String])?.first)
        spin(until: { recorder.first("terminal.child_exited") != nil })
        XCTAssertEqual(recorder.first("block_created")?.payload["block_id"] as? String, child)
        let exited = try XCTUnwrap(recorder.first("terminal.child_exited"))
        XCTAssertEqual("block:" + exited.blockID!.uuidString, child)
        XCTAssertEqual(exited.payload["exit_code"] as? Int, 3)
        XCTAssertEqual(exited.payload["error"] as? String, "exit status 3")
        XCTAssertLessThan(recorder.names().firstIndex(of: "block_created")!, recorder.names().firstIndex(of: "terminal.child_exited")!)

        recorder.events = []
        pane.onBell?()
        pane.onClipboardWritten?("copied text")
        pane.onNotification?(TerminalNotification(pane: pane.id, title: "Build", body: "done"))
        pane.statuses = ["build": ProgramStatus(id: "build", state: 1, kind: 0, progress: 40, app: "cargo", message: "Compiling", title: "Build")]
        pane.statuses = [:]
        pane.cwd = "/tmp/fugue-events"
        XCTAssertEqual(recorder.names(), ["terminal.bell", "terminal.clipboard_written", "terminal.desktop_notification",
                                          "terminal.program_status_changed", "terminal.program_status_removed", "terminal.pwd_changed"])
        XCTAssertEqual(recorder.first("terminal.clipboard_written")?.payload["text"] as? String, "copied text")
        XCTAssertEqual(recorder.first("terminal.desktop_notification")?.payload["body"] as? String, "done")
        let record = try XCTUnwrap(recorder.first("terminal.program_status_changed")?.payload["record"] as? [String: Any])
        XCTAssertEqual(record["state"] as? String, "working"); XCTAssertEqual(record["title"] as? String, "Build")
        XCTAssertEqual(recorder.first("terminal.program_status_removed")?.payload["ids"] as? [String], ["build"])
        let pwd = try XCTUnwrap(recorder.first("terminal.pwd_changed")?.payload["pwd"] as? String)
        XCTAssertTrue(pwd.hasPrefix("file://") && pwd.hasSuffix("/tmp/fugue-events"), pwd)
        XCTAssertTrue(recorder.events.allSatisfy { $0.sessionID == session && $0.blockID == pane.id })

        recorder.events = []
        let created = model.createSession(name: "second", startShell: false, select: false)
        spin(until: { recorder.first("session_created") != nil })
        let info = try XCTUnwrap(recorder.first("session_created")?.payload["session"] as? [String: Any])
        XCTAssertEqual(info["session_id"] as? String, "session:" + created.controlID.uuidString)
        XCTAssertEqual(info["label"] as? String, "second")
        model.closeSession(created.controlID)
        spin(until: { recorder.first("session_destroyed") != nil })
        XCTAssertEqual(recorder.first("session_destroyed")?.payload["session_id"] as? String, "session:" + created.controlID.uuidString)
        _ = delegate
    }

    /// The sidebar menus' tab and session actions over the API, for Fugue Agents' menus: Mute Tab,
    /// Move Tab Up/Down, Move Tab to another session or a new session, and Move Session Up/Down.
    func testSidebarMenuActionsOverTheAPI() throws {
        let (delegate, window, _, router) = try fixture(); defer { window.close(); withExtendedLifetime(delegate) {} }
        let model = window.model
        func call(_ method: String, _ args: [String: Any] = [:]) throws -> [String: Any] {
            try XCTUnwrap(router.call(method, args) as? [String: Any], method)
        }
        model.newTab(command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]))
        model.newTab(command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]))
        let ids = model.tabs.map { "window:" + $0.id.uuidString }
        XCTAssertEqual(ids.count, 3)

        // Mute Tab, as `list` then reports it.
        XCTAssertEqual(try call("session.set_window_muted", ["window_id": ids[1], "muted": true])["muted"] as? Bool, true)
        XCTAssertTrue(model.isTabMuted(model.tabs[1].id))
        let listed = try router.handle(LocalControlRequest(op: "list"))
        let windows = ((listed["sessions"] as? [[String: Any]])?.first?["windows"] as? [[String: Any]]) ?? []
        XCTAssertEqual(windows.map { $0["muted"] as? Bool }, [false, true, false])
        XCTAssertEqual(try call("session.set_window_muted", ["window_id": ids[1], "muted": false])["muted"] as? Bool, false)
        XCTAssertFalse(model.isTabMuted(model.tabs[1].id))
        XCTAssertThrowsError(try router.call("session.set_window_muted", ["window_id": ids[1]]))

        // Move Tab Up / Down: one place; nothing at either end.
        XCTAssertEqual(try call("session.move_window", ["window_id": ids[2], "step": -1])["index"] as? Int, 2)
        XCTAssertEqual(model.tabs.map { "window:" + $0.id.uuidString }, [ids[0], ids[2], ids[1]])
        let atTop = try call("session.move_window", ["window_id": ids[0], "step": -1])
        XCTAssertEqual(atTop["moved"] as? Bool, false)
        XCTAssertEqual(atTop["index"] as? Int, 1)
        XCTAssertEqual(try call("session.move_window", ["window_id": ids[0], "step": 1])["index"] as? Int, 2)
        XCTAssertEqual(model.tabs.map { "window:" + $0.id.uuidString }, [ids[2], ids[0], ids[1]])
        XCTAssertThrowsError(try router.call("session.move_window", ["window_id": ids[0], "step": 2]))

        // Move Tab to another session, then to a new session.
        let second = model.createSession(name: "second", startShell: false, select: false)
        let secondID = "session:" + second.controlID.uuidString
        let moved = try call("session.move_window", ["window_id": ids[1], "to_session_id": secondID])
        XCTAssertEqual(moved["session_id"] as? String, secondID)
        XCTAssertEqual(second.tabs.map { "window:" + $0.id.uuidString }, [ids[1]])
        XCTAssertEqual(model.tabs.count, 2)
        XCTAssertThrowsError(try router.call("session.move_window", ["window_id": ids[0], "to_session_id": "session:" + model.controlID.uuidString]))
        // Fugue Agents moves it with `select: false`: the window keeps showing its session.
        XCTAssertTrue(window.model === model)
        let fresh = try call("session.move_window", ["window_id": ids[0], "to": "new_session", "select": false])
        let freshID = try XCTUnwrap(fresh["session_id"] as? String)
        XCTAssertNotEqual(freshID, "session:" + model.controlID.uuidString)
        XCTAssertEqual(model.tabs.count, 1)
        XCTAssertTrue(window.model === model, "select: false must not switch the window to the new session")
        let freshModel = try XCTUnwrap(model.sessionStore.sessions.first { "session:" + $0.controlID.uuidString == freshID })
        XCTAssertEqual(freshModel.tabs.map { "window:" + $0.id.uuidString }, [ids[0]])
        XCTAssertEqual(
            model.sessionStore.sessions.filter { $0.tabs.contains { "window:" + $0.id.uuidString == ids[0] } }.count, 1,
            "the moved tab is in one session only")
        XCTAssertThrowsError(try router.call("session.move_window", ["window_id": ids[2], "to": "new_session"]),
                             "a session's only tab stays, as the menu's New Session is disabled")
        XCTAssertThrowsError(try router.call("session.move_window", ["window_id": ids[2], "to": "elsewhere"]))

        // Move Session Up / Down.
        let order = { model.sessionStore.sessions.map { "session:" + $0.controlID.uuidString } }
        let before = order()
        XCTAssertEqual(before.count, 3)
        let last = try XCTUnwrap(before.last)
        let up = try call("session.move", ["session_id": last, "step": -1])
        XCTAssertEqual(up["moved"] as? Bool, true)
        XCTAssertEqual(order(), [before[0], before[2], before[1]])
        let first = try XCTUnwrap(order().first)
        XCTAssertEqual(try call("session.move", ["session_id": first, "step": -1])["moved"] as? Bool, false)
        XCTAssertEqual(try call("session.move", ["session_id": first, "step": 1])["index"] as? Int, 2)
        XCTAssertNotNil(LocalControlAPICatalog.method(named: "session.set_window_muted"))
    }

    /// The tab menu's Copy Web Shell Link for Fugue Agents: `list` says whether the menu offers it
    /// (`web_shell`, Web Shell on), and `session.web_shell_link` gives the link or refuses while
    /// Web Shell is off. (Turning Web Shell on here would open its HTTP port, so only off is run.)
    func testWebShellLinkOverTheAPIFollowsWebShell() throws {
        let (delegate, window, pane, router) = try fixture(); defer { window.close(); withExtendedLifetime(delegate) {} }
        let listed = try router.handle(LocalControlRequest(op: "list"))
        let windows = ((listed["sessions"] as? [[String: Any]])?.first?["windows"] as? [[String: Any]]) ?? []
        XCTAssertEqual(windows.map { $0["web_shell"] as? Bool }, [false])
        XCTAssertFalse(MainActor.assumeIsolated { window.model.offersWebShellLink })
        XCTAssertThrowsError(try router.call("session.web_shell_link", ["block_id": "block:" + pane.id.uuidString])) { error in
            XCTAssertTrue("\(error)".contains("Web Shell is off"), "\(error)")
        }
        let windowID = "window:" + (window.model.tabs.first?.id.uuidString ?? "")
        XCTAssertThrowsError(try router.call("session.web_shell_link", ["window_id": windowID]))
        XCTAssertThrowsError(try router.call("session.web_shell_link", ["block_id": "block:" + UUID().uuidString])) { error in
            XCTAssertTrue("\(error)".contains("not_found"), "\(error)")
        }
        XCTAssertNotNil(LocalControlAPICatalog.method(named: "session.web_shell_link"))
    }

    func testAPIMethodsMirrorReferenceSessionMethods() throws {
        let (delegate, window, pane, router) = try fixture(); defer { window.close(); withExtendedLifetime(delegate) {} }
        let model = window.model, blockID = "block:" + pane.id.uuidString
        func call(_ method: String, _ args: [String: Any] = [:]) throws -> [String: Any] {
            try XCTUnwrap(router.call(method, args) as? [String: Any], method)
        }
        let sessions = try call("session.list")["sessions"] as? [[String: Any]]
        XCTAssertEqual(sessions?.first?["session_id"] as? String, "session:" + model.controlID.uuidString)
        var view = try call("session.view")
        let firstWindow = try XCTUnwrap((view["windows"] as? [[String: Any]])?.first)
        XCTAssertEqual((firstWindow["layers"] as? [[String: Any]])?.first?["kind"] as? String, "tiled")
        XCTAssertEqual((firstWindow["layout"] as? [String: Any])?["block"] as? NSDictionary, ["block_id": blockID])

        let created = try call("session.new_window", [
            "window_label": "logs", "focus": false,
            "layout": ["split": ["direction": "horizontal", "ratio": 0.3,
                                 "before": ["block": ["options": ["command": ["/usr/bin/tail", "-f", "/dev/null"]]]],
                                 "after": ["block": ["label": "right", "options": ["command": ["/usr/bin/tail", "-f", "/dev/null"]]]]]],
        ])
        let newBlocks = try XCTUnwrap(created["block_ids"] as? [String])
        XCTAssertEqual(newBlocks.count, 2)
        let newWindow = try XCTUnwrap(created["window_id"] as? String)
        view = try call("session.view")
        let windows = try XCTUnwrap(view["windows"] as? [[String: Any]])
        XCTAssertEqual(windows.count, 2)
        let logs = try XCTUnwrap(windows.first { $0["window_id"] as? String == newWindow })
        XCTAssertEqual(logs["label"] as? String, "logs")
        let split = try XCTUnwrap((logs["layout"] as? [String: Any])?["split"] as? [String: Any])
        XCTAssertEqual(split["direction"] as? String, "horizontal")
        XCTAssertEqual(split["ratio"] as? Double ?? 0, 0.3, accuracy: 0.001)
        XCTAssertEqual(view["active_window_id"] as? String, "window:" + window.model.tabs[0].id.uuidString, "focus=false keeps the active window")
        let blocks = try XCTUnwrap(try call("session.list_blocks")["blocks"] as? [[String: Any]])
        XCTAssertEqual(blocks.count, 3)
        XCTAssertEqual(blocks.first { $0["block_id"] as? String == newBlocks[1] }?["label"] as? String, "right")

        let described = try call("session.describe_block", ["block_id": blockID])
        XCTAssertEqual(described["placement"] as? String, "tiled")
        XCTAssertEqual(described["creator_name"] as? String, "com.superlogical.terminal")
        XCTAssertTrue((described["methods"] as? [String])?.contains("program_status") == true)

        let bytes = Array("api format check\r\n".utf8); tc_terminal_write(pane.engine, bytes, bytes.count)
        XCTAssertTrue((try call("com.superlogical.terminal.format", ["block_id": blockID, "trim": true])["text"] as? String)?.contains("api format check") == true)
        XCTAssertTrue((try call("block.method", ["block_id": blockID, "method": "title"])["title"] as? String) != nil)
        XCTAssertEqual(try call("com.superlogical.terminal.size", ["block_id": blockID])["columns"] as? Int, Int(pane.controlMetrics.columns))
        XCTAssertEqual(try call("com.superlogical.terminal.write", ["block_id": blockID, "data": "x"])["written"] as? Int, 1)
        XCTAssertEqual(try call("com.superlogical.terminal.pwd", ["block_id": blockID])["path"] as? String, pane.currentDirectory())
        pane.statuses = ["": ProgramStatus(id: "", state: 2, kind: 0, progress: -1, app: "make", message: "", title: "")]
        XCTAssertEqual(((try call("com.superlogical.terminal.program_status", ["block_id": blockID])["records"] as? [String: Any])?[""] as? [String: Any])?["state"] as? String, "done")
        XCTAssertNoThrow(try call("com.superlogical.terminal.reset", ["block_id": blockID]))
        XCTAssertThrowsError(try router.call("com.superlogical.terminal.resize", ["block_id": blockID, "columns": 10]))
        XCTAssertThrowsError(try router.call("session.detach_block", ["block_id": blockID])) { error in
            XCTAssertTrue(error.localizedDescription.hasPrefix("method_not_found"))
        }
        XCTAssertThrowsError(try router.call("session.focus_block", ["block_id": "block:" + UUID().uuidString])) { error in
            XCTAssertTrue(error.localizedDescription.hasPrefix("not_found"))
        }

        XCTAssertEqual(try call("session.set_block_label", ["block_id": blockID, "label": "  editor "])["label"] as? String, "editor")
        XCTAssertEqual(pane.label, "editor")
        XCTAssertEqual(try call("session.set_window_label", ["window_id": newWindow, "label": "tail"])["label"] as? String, "tail")
        XCTAssertEqual(try call("session.set_label", ["label": "work"])["label"] as? String, "work")
        XCTAssertEqual(model.workspaceName, "work")
        XCTAssertEqual(try call("session.move_window", ["window_id": newWindow, "index": 1])["index"] as? Int, 1)
        XCTAssertEqual(model.tabs.first?.id.uuidString, String(newWindow.dropFirst(7)))
        _ = try call("session.focus_window", ["window_id": newWindow])
        XCTAssertEqual(model.selectedTab?.uuidString, String(newWindow.dropFirst(7)))
        _ = try call("session.focus_block", ["block_id": newBlocks[0]])
        _ = try call("session.focus_next_pane")
        XCTAssertEqual("block:" + (model.currentTab?.focused.uuidString ?? ""), newBlocks[1])
        _ = try call("session.focus_next_pane")
        XCTAssertEqual("block:" + (model.currentTab?.focused.uuidString ?? ""), newBlocks[1], "no wrap by default")
        _ = try call("session.focus_next_pane", ["wrap": true])
        XCTAssertEqual("block:" + (model.currentTab?.focused.uuidString ?? ""), newBlocks[0])
        _ = try call("session.resize_pane", ["direction": "horizontal", "before_block_id": newBlocks[0], "after_block_id": newBlocks[1], "ratio": 0.6])
        guard case let .split(_, _, ratio, _, _)? = model.currentTab?.layout else { return XCTFail("split") }
        XCTAssertEqual(ratio, 0.6, accuracy: 0.001)
        _ = try call("session.swap_blocks", ["block_id": newBlocks[0], "other_block_id": newBlocks[1]])
        XCTAssertEqual(model.currentTab?.layout.panes.map { "block:" + $0.uuidString }, [newBlocks[1], newBlocks[0]])
        XCTAssertEqual(try call("session.zoom_block", ["block_id": newBlocks[0], "zoom": true])["zoomed"] as? Bool, true)
        XCTAssertEqual(try call("session.zoom_block", ["block_id": newBlocks[0], "zoom": false])["zoomed"] as? Bool, false)
        let floated = try call("session.float_block", ["block_id": newBlocks[1]])
        let layer = try XCTUnwrap(floated["layer_id"] as? String)
        XCTAssertEqual(try call("session.describe_block", ["block_id": newBlocks[1]])["placement"] as? String, "floating")
        _ = try call("session.close_layer", ["layer_id": layer])
        spin(until: { model.panes.values.first { "block:" + $0.id.uuidString == newBlocks[1] } == nil })
        _ = try call("session.close_window", ["window_id": newWindow])
        XCTAssertEqual(model.tabs.count, 1)
        XCTAssertThrowsError(try router.call("session.new_window", ["layout": ["block": ["flavor": "com.example.other"]]]))
    }

    func testScriptsStreamsAndWaitOverTheControlSocket() throws {
        let (delegate, window, pane, _) = try fixture(); defer { window.close() }
        let directory = URL(fileURLWithPath: "/tmp/fugue-events-" + String(UUID().uuidString.prefix(8)))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("app.sock").path
        let server = try LocalControlServer(path: path, delegate: delegate); defer { server.stop() }
        let session = "session:" + window.model.controlID.uuidString, blockID = "block:" + pane.id.uuidString

        // A session-scoped stream: acknowledgement, then events as NDJSON lines.
        var streamLines: [[String: Any]] = [], acknowledgement: [String: Any] = [:]
        var reader: LocalControlLineReader?
        let opened = expectation(description: "stream opened")
        DispatchQueue.global().async {
            do {
                let (stream, ack) = try LocalControlSocket.openStream(LocalControlRequest(op: "events", session: session, scope: "session"), path: path)
                reader = stream; acknowledgement = ack
                opened.fulfill()
                while let line = try stream.next(timeout: 30) {
                    let value = try JSONSerialization.jsonObject(with: line) as! [String: Any]
                    DispatchQueue.main.async { streamLines.append(value) }
                }
            } catch {}
        }
        wait(for: [opened], timeout: 30)
        XCTAssertEqual(acknowledgement["session_id"] as? String, session)
        pane.onBell?()
        spin(until: { !streamLines.isEmpty })
        let inner = (streamLines[0]["payload"] as? [String: Any])?["event"] as? [String: Any]
        XCTAssertEqual(((inner?["payload"] as? [String: Any])?["name"]) as? String, "bell")
        reader?.shutdown()

        // A script: create a split, wait for its exit, then handle a bell and stop.
        var output = Data(), errors: [String] = [], status: Int32?
        var options = LuaScriptRuntime.Options()
        options.sessionID = session; options.blockID = blockID; options.scopeSession = session; options.scopeLabel = "fixture"
        let script = """
        fugue.on("terminal.bell", function(ctx, ev)
          assert(ctx.block_id == fugue.block_id and ev.type == "block_event" and ev.name == "bell")
          fugue.stop(11)
        end)
        local split, err = fugue.session.new_split{
          anchor_id = fugue.block_id, direction = "vertical", side = "after",
          layout = fugue.layout.block{ options = { command = { "/bin/sh", "-c", "exit 7" } } },
        }
        if err ~= nil then error(err, 0) end
        local id = split.block_ids[1]
        local ev, ctx = fugue.wait("terminal.child_exited", { block_id = id }, 60)
        if ev == nil then error("timed out", 0) end
        local missing, why = fugue.session.detach_block{ block_id = id }
        local title = fugue.block.call("com.superlogical.terminal", "title", {}).title
        fugue.call("block.close", { block_id = id })
        local closed = fugue.wait("block_closed", function(e) return e.block_id == id end, 30)
        return { exit = ev.exit_code, ctx = ctx.session_id == fugue.session_id, missing = missing == nil and why:match("^method_not_found") ~= nil,
                 title = type(title), closed = closed ~= nil, list = #fugue.call("session.list").sessions }
        """
        let runtime = LuaScriptRuntime(options: options, transport: LocalControlSocketTransport(path: path),
                                       standardOutput: { data in DispatchQueue.main.async { output.append(data) } },
                                       standardError: { text in DispatchQueue.main.async { errors.append(text) } })
        DispatchQueue.global().async {
            let result = runtime.run(code: script, chunkName: "=test", directory: "/tmp")
            DispatchQueue.main.async { status = result }
        }
        spin(until: { !output.isEmpty || status != nil })
        XCTAssertEqual(String(decoding: output, as: UTF8.self), #"{"closed":true,"ctx":true,"exit":7,"list":1,"missing":true,"title":"string"}"# + "\n", "\(errors)")
        spin(until: { errors.contains("listening: 1 handler, session fixture; Ctrl-C to stop") || status != nil })
        pane.onBell?()
        spin(until: { status != nil })
        XCTAssertEqual(status, 11, "\(errors)")

        // fugue wait: the exit status of a terminal's program.
        let split = try XCTUnwrap(LocalControlRouter(delegate).call("session.new_split", [
            "anchor_id": blockID, "direction": "horizontal", "side": "after",
            "layout": ["block": ["options": ["command": ["/bin/sh", "-c", "sleep 1; exit 5"]]]],
        ]) as? [String: Any])
        let target = try XCTUnwrap((split["block_ids"] as? [String])?.first)
        var waited: Int32?
        DispatchQueue.global().async {
            let result = (try? LocalControlCommand.wait(target: target, session: nil, duration: 60, json: false, path: path)) ?? -1
            DispatchQueue.main.async { waited = result }
        }
        spin(until: { waited != nil })
        XCTAssertEqual(waited, 5)
        var immediate: Int32?
        DispatchQueue.global().async {
            let result = (try? LocalControlCommand.wait(target: target, session: nil, duration: 5, json: false, path: path)) ?? -1
            DispatchQueue.main.async { immediate = result }
        }
        spin(until: { immediate != nil })
        XCTAssertEqual(immediate, 5, "a terminal that already exited returns its status at once")
    }

    func testStalledEventStreamCapsBacklogAndClosesImmediately() throws {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        defer { if fds[1] >= 0 { Darwin.close(fds[1]) } }
        var smallBuffer: Int32 = 4096
        setsockopt(fds[0], SOL_SOCKET, SO_SNDBUF, &smallBuffer, socklen_t(MemoryLayout.size(ofValue: smallBuffer)))
        setsockopt(fds[1], SOL_SOCKET, SO_RCVBUF, &smallBuffer, socklen_t(MemoryLayout.size(ofValue: smallBuffer)))
        LocalControlSocket.configure(fds[0])

        let stream = LocalControlEventStream(fds[0], maximumPendingWrites: 8)
        var closeCount = 0
        stream.onClose = { _ in closeCount += 1 }
        stream.start(.all, acknowledgement: ["ok": true, "protocol": 1])
        XCTAssertTrue(FugueEventBus.shared.hasSubscribers)

        let payload = Data(repeating: UInt8(ascii: "x"), count: 16_384)
        let started = ProcessInfo.processInfo.systemUptime
        for _ in 0..<64 {
            stream.send(payload)
            if stream.isClosed { break }
        }
        XCTAssertTrue(stream.isClosed, "a stalled subscriber exceeding the pending write cap must close immediately")
        spin(2, "stalled stream close callback", until: { closeCount == 1 && !FugueEventBus.shared.hasSubscribers })
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        XCTAssertLessThan(elapsed, 1.5, "stalled stream teardown must not wait on queued 3-second write timeouts")
        spin(2, "pending writes drained", until: { stream.pendingWriteCount == 0 })
    }

    func testCloseUnblocksBlockedEventStreamWriteImmediately() throws {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        defer { if fds[1] >= 0 { Darwin.close(fds[1]) } }
        var smallBuffer: Int32 = 4096
        setsockopt(fds[0], SOL_SOCKET, SO_SNDBUF, &smallBuffer, socklen_t(MemoryLayout.size(ofValue: smallBuffer)))
        setsockopt(fds[1], SOL_SOCKET, SO_RCVBUF, &smallBuffer, socklen_t(MemoryLayout.size(ofValue: smallBuffer)))
        LocalControlSocket.configure(fds[0])

        let stream = LocalControlEventStream(fds[0], maximumPendingWrites: 64)
        var closedCallback = false
        stream.onClose = { _ in closedCallback = true }
        stream.start(.server, acknowledgement: ["ok": true, "protocol": 1])

        // Fill the socket send buffer so the writer queue blocks inside Darwin.write (3s SO_SNDTIMEO).
        let chunk = Data(repeating: UInt8(ascii: "a"), count: 16_384)
        for _ in 0..<12 { stream.send(chunk) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(stream.isClosed)

        let started = ProcessInfo.processInfo.systemUptime
        stream.close()
        XCTAssertTrue(stream.isClosed)
        spin(2, "blocked stream drained after close", until: { closedCallback && stream.pendingWriteCount == 0 })
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        XCTAssertLessThan(elapsed, 1.5, "close() must shutdown(fd, SHUT_RDWR) and abort queued writes instead of waiting for SO_SNDTIMEO")
    }

    func testCloseOnExitCleansUpSubscriptionOnManualCloseAndNormalExit() throws {
        let (delegate, window, pane, router) = try fixture()
        defer { window.close(); withExtendedLifetime(delegate) {} }
        let model = window.model
        let beforeCount = LocalControlAPI.activeCloseOnExitCount

        // Manual close before process exit must drop the closeOnExit subscription immediately.
        let manual = try XCTUnwrap(router.call("session.new_split", [
            "anchor_id": "block:" + pane.id.uuidString, "direction": "horizontal", "side": "after",
            "layout": ["block": ["options": [
                "command": ["/usr/bin/tail", "-f", "/dev/null"],
                "exit": ["on_completion": true],
            ]]],
        ]) as? [String: Any])
        let manualRaw = try XCTUnwrap((manual["block_ids"] as? [String])?.first)
        let manualID = try XCTUnwrap(UUID(uuidString: String(manualRaw.dropFirst("block:".count))))
        XCTAssertEqual(LocalControlAPI.activeCloseOnExitCount, beforeCount + 1)
        let tabID = try XCTUnwrap(model.tabs.first { $0.paneIDs.contains(manualID) }?.id)
        model.closePaneInTab(tabID, pane: manualID)
        spin(2, "manual close cleans up closeOnExit subscription", until: {
            LocalControlAPI.activeCloseOnExitCount == beforeCount
        })

        // Normal process exit must still auto-close the pane and remove the subscription.
        let exiting = try XCTUnwrap(router.call("session.new_split", [
            "anchor_id": "block:" + pane.id.uuidString, "direction": "horizontal", "side": "after",
            "layout": ["block": ["options": [
                "command": ["/bin/sh", "-c", "exit 0"],
                "exit": ["on_completion": true],
            ]]],
        ]) as? [String: Any])
        let exitingRaw = try XCTUnwrap((exiting["block_ids"] as? [String])?.first)
        let exitingID = try XCTUnwrap(UUID(uuidString: String(exitingRaw.dropFirst("block:".count))))
        spin(10, "exiting pane closed automatically", until: {
            model.panes[exitingID] == nil && LocalControlAPI.activeCloseOnExitCount == beforeCount
        })
    }

    func testClosingEventStreamBeforeStartDoesNotTrapOrSubscribe() throws {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        defer { if fds[1] >= 0 { Darwin.close(fds[1]) } }

        let stream = LocalControlEventStream(fds[0])
        var closeCount = 0
        stream.onClose = { _ in closeCount += 1 }
        stream.close()
        XCTAssertTrue(stream.isClosed)
        XCTAssertEqual(closeCount, 1)

        // Calling start() after close() must be a safe no-op (no suspended DispatchSource release trap, no subscription).
        stream.start(.all, acknowledgement: ["ok": true, "protocol": 1])
        XCTAssertTrue(stream.isClosed)
        XCTAssertFalse(FugueEventBus.shared.hasSubscribers)
        XCTAssertEqual(closeCount, 1)
    }

    func testEventBusSkipsFileURLAndPayloadWorkWithoutSubscribers() throws {
        let (delegate, window, pane, _) = try fixture()
        defer { window.close(); withExtendedLifetime(delegate) {} }
        let bus = FugueEventBus.shared
        let savedBuilder = bus.fileURLBuilder
        defer { bus.fileURLBuilder = savedBuilder }

        var fileURLCalls = 0
        bus.fileURLBuilder = { path in
            fileURLCalls += 1
            return FugueEventBus.fileURL(path)
        }
        XCTAssertFalse(bus.hasSubscribers)

        pane.cwd = "/tmp/no-subscriber-pwd"
        pane.onBell?()
        pane.onClipboardWritten?("ignored")
        XCTAssertEqual(fileURLCalls, 0, "cwd changes with zero subscribers must not evaluate fileURL / gethostname")

        var delivered: [FugueEvent] = []
        let sub = bus.subscribe(.all) { delivered.append($0) }
        defer { bus.unsubscribe(sub) }

        pane.cwd = "/tmp/with-subscriber-pwd"
        XCTAssertEqual(fileURLCalls, 1)
        XCTAssertEqual(delivered.last?.name, "pwd_changed")
    }
}
