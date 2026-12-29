import AppKit
import Foundation
import FugueControlProtocol
import FugueStatusGlyphs
import SwiftUI
import XCTest
@testable import Fugue
import FugueTestDefaults

/// An agent's to-do list (`activity.todos`) in Fugue, against a real debug fugue-server
/// (`cargo build --bin fugue-server` in server/): the server reads a Claude Code `TodoWrite` from
/// the agent's log, Fugue decodes the list with the block's activity, the control API relays it
/// verbatim and forwards `todos` (`block.method`, the list and its status history) to the
/// block's server, and the tab's hover card and Activity row show it. With
/// `FUGUE_DECK_RENDER_DIR` set, the render probe saves the hover card and the Activity rows,
/// light and dark, in Simplified Chinese.
final class FugueTodosTests: XCTestCase {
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

    private func spin(_ seconds: TimeInterval) { _ = runLoop(until: seconds) { false } }

    // MARK: A server with an agent home

    private struct Server {
        let process: Process
        let stateDir: URL
        var home: URL { stateDir.appendingPathComponent("home") }
        func stop() {
            if process.isRunning { process.terminate(); process.waitUntilExit() }
            try? FileManager.default.removeItem(at: stateDir)
        }
    }

    /// The server reads agents' logs under `FUGUE_AGENT_HOME` (here, inside its state folder).
    private func startServer() throws -> Server {
        let bin = TestServerBinary.url(.debug).path
        guard FileManager.default.isExecutableFile(atPath: bin) else {
            throw XCTSkip("build server/ first (cargo build --bin fugue-server)")
        }
        let stateDir = URL(fileURLWithPath: "/tmp/fg-todo-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = [
            "--state-dir", stateDir.path,
            "--socket", stateDir.appendingPathComponent("server.sock").path,
            "--control-socket", stateDir.appendingPathComponent("control.sock").path,
            "--http-bind", "127.0.0.1:0", "--relay", "none",
        ]
        var env = ProcessInfo.processInfo.environment
        env["FUGUE_AGENT_HOME"] = stateDir.appendingPathComponent("home").path
        proc.environment = env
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

    private func defaults() throws -> (UserDefaults, String) {
        let suite = TestDefaults.name("fugue-todos-\(UUID().uuidString)")
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return (defaults, suite)
    }

    /// A Claude Code session for the pane's process, as the agent writes it: its session file
    /// under `~/.claude/sessions/<pid>.json` and its log in the project folder.
    private struct ClaudeLog {
        let url: URL
        func append(_ records: [[String: Any]]) throws {
            if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            handle.seekToEndOfFile()
            for record in records {
                handle.write(try JSONSerialization.data(withJSONObject: record))
                handle.write(Data("\n".utf8))
            }
        }
    }

    private func claudeLog(_ server: Server, client: FugueServerClient, pane: TerminalPane, cwd: String = "/work/todos") throws -> ClaudeLog {
        let inspect = try XCTUnwrap(try JSONSerialization.jsonObject(with: client.callRaw(
            method: "block.inspect", params: ["block_id": try XCTUnwrap(pane.serverBlockID)])) as? [String: Any])
        let pid = try XCTUnwrap(inspect["pid"] as? Int)
        let sessionID = "s-\(UUID().uuidString.prefix(8))"
        let sessions = server.home.appendingPathComponent(".claude/sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["sessionId": sessionID, "cwd": cwd])
            .write(to: sessions.appendingPathComponent("\(pid).json"))
        let project = server.home.appendingPathComponent(".claude/projects/" + cwd.replacingOccurrences(of: "/", with: "-"))
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let log = ClaudeLog(url: project.appendingPathComponent("\(sessionID).jsonl"))
        try log.append([["type": "user", "isSidechain": false, "message": ["role": "user", "content": "do the things"]]])
        return log
    }

    private func todoWrite(_ id: String, _ todos: [(String, String)]) -> [String: Any] {
        ["type": "assistant", "isSidechain": false, "message": [
            "id": "m-\(id)", "stop_reason": "tool_use",
            "content": [["type": "tool_use", "id": id, "name": "TodoWrite", "input": ["todos":
                todos.map { ["content": $0.0, "status": $0.1, "activeForm": "Doing: \($0.0)"] }]]],
        ] as [String: Any]]
    }

    /// An OSC 7501 report written through `cat`, which writes back what is typed (a shell in the
    /// foreground would make the block a shell's, not an agent's).
    private func report(_ pane: TerminalPane, _ state: String) {
        pane.send(Data("\u{1b}]7501;state=\(state):app=claude-code\u{7}\n".utf8))
    }

    private struct Fixture {
        let server: Server
        let client: FugueServerClient
        let model: WorkspaceModel
        let pane: TerminalPane
        let router: LocalControlRouter
        let log: ClaudeLog
        let window: WorkspaceWindow
        var blockID: String { "block:" + pane.id.uuidString }
    }

    private func withAgent(chinese: Bool = false, _ body: (Fixture) throws -> Void) throws {
        let server = try startServer()
        defer { server.stop() }
        let client = try connect(server)
        defer { client.disconnect() }
        XCTAssertTrue(client.features?.contains(agentTodosFeature) == true, "the server reads to-do lists")
        let session = try client.createSession(label: "todos", cwd: "/tmp", command: rawInputCommand(["/bin/cat"]), cols: 80, rows: 24)
        let (defaults, _) = try defaults()
        if chinese { defaults.set(AppLanguage.simplifiedChinese.rawValue, forKey: AppLanguage.defaultsKey) }
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false, sessionStore: WorkspaceSessionStore(),
                                   controlID: session.uuid, serverClient: client)
        model.attachToServerSession(session, client: client)
        defer { model.closeAll() }
        let pane = try XCTUnwrap(model.focusedPane)
        let window = WorkspaceWindow(model: model)
        defer { window.close() }
        let delegate = AppDelegate()
        delegate.windows = [window]
        let log = try claudeLog(server, client: client, pane: pane)
        try body(Fixture(server: server, client: client, model: model, pane: pane, router: LocalControlRouter(delegate), log: log, window: window))
    }

    private func blockMethod(_ f: Fixture, _ name: String, _ args: [String: Any] = [:]) throws -> [String: Any] {
        try XCTUnwrap(try f.router.call("block.method", ["block_id": f.blockID, "method": name, "args": args]) as? [String: Any])
    }

    // MARK: Tests

    /// `todos` is forwarded to the block's server like the other activity ops: the list and the
    /// history of its items' status changes; the listing relays the list inside `activity`.
    func testTheTodosOpIsForwardedToTheBlocksServer() throws {
        XCTAssertEqual(LocalControlRouter.forwardedBlockMethod(of: LocalControlRequest(
            op: "call", args: ["method": .string("todos")], method: "block.method")), "todos",
            "answered off the main thread by the block's server")
        XCTAssertTrue(LocalControlAPICatalog.blockMethods.contains { $0.name == "todos" }, "the catalog lists it")
        try withAgent { f in
            // A shell: the server reads no list for it.
            let shell = try blockMethod(f, "todos")
            XCTAssertEqual(shell["supported"] as? Bool, false, "\(shell)")
            XCTAssertNil(shell["todos"])
            XCTAssertNil(f.pane.serverActivity?.todos)

            try f.log.append([todoWrite("toolu_1", [("One", "in_progress"), ("Two", "pending"), ("Three", "pending")])])
            report(f.pane, "working")
            XCTAssertTrue(runLoop(until: 8) { f.pane.serverActivity?.todos?.total == 3 }, "the list reaches the pane")
            let list = try XCTUnwrap(f.pane.serverActivity?.todos)
            XCTAssertEqual(list.source, "claude_todowrite")
            XCTAssertEqual(list.current, "Doing: One")
            XCTAssertEqual(list.items.first?.shownText, "Doing: One")
            XCTAssertEqual(list.rowProgressText, "0/3")

            try f.log.append([todoWrite("toolu_2", [("One", "completed"), ("Two", "in_progress"), ("Three", "pending")])])
            XCTAssertTrue(runLoop(until: 8) { f.pane.serverActivity?.todos?.done == 1 }, "a list change alone is a new activity")
            XCTAssertEqual(f.pane.serverActivity?.phase, "working")

            let todos = try blockMethod(f, "todos")
            XCTAssertEqual(todos["supported"] as? Bool, true)
            XCTAssertEqual(todos["agent"] as? String, "claude")
            let decoded = try XCTUnwrap(AgentTodosResult.parse(todos))
            XCTAssertEqual(decoded.todos?.progressText, "1/3")
            XCTAssertEqual(decoded.history.count, 2, "\(todos)")
            XCTAssertEqual(decoded.history.first?.text, "One")
            XCTAssertEqual(decoded.history.first?.from, .in_progress)
            XCTAssertEqual(decoded.history.first?.to, .completed)
            XCTAssertEqual(decoded.history.first?.summary, "完成")

            // The listing relays the list verbatim inside the block's activity.
            let sessions = try XCTUnwrap(try f.router.handle(LocalControlRequest(op: "list"))["sessions"] as? [[String: Any]])
            let block = try XCTUnwrap(sessions.flatMap { $0["windows"] as? [[String: Any]] ?? [] }
                .flatMap { $0["blocks"] as? [[String: Any]] ?? [] }.first { $0["block_id"] as? String == f.blockID })
            let relayed = try XCTUnwrap((block["activity"] as? [String: Any])?["todos"] as? [String: Any])
            XCTAssertEqual(relayed["done"] as? Int, 1)
            XCTAssertEqual(relayed["total"] as? Int, 3)
            XCTAssertEqual((relayed["items"] as? [[String: Any]])?.first?["status"] as? String, "completed")
            XCTAssertTrue((block["server_features"] as? [String])?.contains(agentTodosFeature) == true)
        }
    }

    /// The hover card and the Activity row show the list while it is open; a finished list
    /// stays in the card for the rest of its turn and leaves the row's "3/7" at once.
    func testTheHoverCardAndActivityRowShowTheList() throws {
        try withAgent { f in
            let tab = try XCTUnwrap(f.model.currentTab)
            XCTAssertNil(TabHoverCardLogic.content(for: tab.id, in: f.model)?.todos, "no list, nothing in the card")

            try f.log.append([todoWrite("toolu_1", [("One", "completed"), ("Two", "in_progress"), ("Three", "pending")])])
            report(f.pane, "working")
            XCTAssertTrue(runLoop(until: 8) { f.pane.serverActivity?.todos?.total == 3 })
            let card = try XCTUnwrap(TabHoverCardLogic.content(for: tab.id, in: f.model)?.todos)
            XCTAssertFalse(card.allDone)
            XCTAssertEqual(card.list.progressText, "1/3")
            XCTAssertEqual(card.window.items.map(\.shownText), ["One", "Doing: Two", "Three"])
            XCTAssertEqual(f.pane.serverActivity?.todos?.rowProgressText, "1/3", "the Activity row's progress")

            // A split pane without a list does not hide the agent's list from the tab's card.
            let shell = try XCTUnwrap(f.model.split(.right, pane: f.pane.id, command: TerminalLaunchCommand(arguments: ["/bin/sh"]), focus: true))
            XCTAssertTrue(runLoop(until: 5) { shell.serverActivity != nil })
            XCTAssertEqual(TabHoverCardLogic.content(for: tab.id, in: f.model)?.todos?.list.progressText, "1/3")

            try f.log.append([todoWrite("toolu_2", [("One", "completed"), ("Two", "completed"), ("Three", "completed")])])
            XCTAssertTrue(runLoop(until: 8) { f.pane.serverActivity?.todos?.isComplete == true })
            XCTAssertEqual(TabHoverCardLogic.content(for: tab.id, in: f.model)?.todos?.allDone, true, "全部完成 for the rest of the turn")
            XCTAssertNil(f.pane.serverActivity?.todos?.rowProgressText)

            // The next turn: the finished list leaves the card.
            report(f.pane, "done")
            XCTAssertTrue(runLoop(until: 5) { f.pane.serverActivity?.phase == "done" })
            report(f.pane, "working")
            XCTAssertTrue(runLoop(until: 5) { (f.pane.serverActivity?.turn ?? 0) > (f.pane.serverActivity?.todos?.turn ?? 0) })
            XCTAssertNil(TabHoverCardLogic.content(for: tab.id, in: f.model)?.todos)
        }
    }

    /// The window a long list shows in the card: eight rows with the item worked on in view.
    func testALongListFitsTheCard() {
        let items = (1...14).map { AgentTodoItem(text: "Step \($0)", status: $0 <= 7 ? .completed : $0 == 8 ? .in_progress : .pending) }
        let todos = TabHoverTodos(list: AgentTodoList(items: items, turn: 1), allDone: false)
        let window = todos.window
        XCTAssertEqual(window.skippedDone, 6)
        XCTAssertEqual(window.items.count, TabHoverTodos.limit - 1)
        XCTAssertEqual(window.items.first?.text, "Step 7")
        XCTAssertEqual(window.more, 1)
    }

    // MARK: Render probe

    func testRenderHoverCardAndActivity() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        let language = Localization.shared.language
        Localization.shared.set(.simplifiedChinese)
        defer { Localization.shared.set(language) }
        try withAgent(chinese: true) { f in
            let other = try XCTUnwrap(f.model.newTab(command: TerminalLaunchCommand(arguments: rawInputCommand(["/bin/cat"])), label: "Long list", focus: false))
            _ = try? f.model.setTabLabel(try XCTUnwrap(f.model.tabs.first).id, label: "To-do UI")
            let otherLog = try claudeLog(f.server, client: f.client, pane: other, cwd: "/work/long")
            try f.log.append([todoWrite("toolu_1", [
                ("Read the activity crate", "completed"), ("Decode activity.todos in Fugue", "completed"),
                ("Show the list in the hover card", "in_progress"), ("Add 3/7 to the Activity row", "pending"),
                ("Render probes, light and dark", "pending"),
            ])])
            try otherLog.append([todoWrite("toolu_2", (1...13).map { ("Port screen fixture \($0)", $0 <= 6 ? "completed" : $0 == 7 ? "in_progress" : "pending") })])
            report(f.pane, "working")
            report(other, "working")
            XCTAssertTrue(runLoop(until: 8) { f.pane.serverActivity?.todos?.total == 5 && other.serverActivity?.todos?.total == 13 })

            func save(_ view: NSView, _ name: String) throws {
                view.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
            }
            func host<V: View>(_ root: V, dark: Bool, width: CGFloat) -> (NSWindow, NSHostingView<V>) {
                let view = NSHostingView(rootView: root)
                view.frame = NSRect(x: 0, y: 0, width: width, height: 400)
                let panel = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                panel.isReleasedWhenClosed = false
                panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                panel.contentView = view
                panel.alphaValue = 0
                panel.orderBack(nil)
                spin(0.4)
                let fitting = view.fittingSize
                view.frame.size = NSSize(width: width, height: max(40, fitting.height))
                panel.setContentSize(view.frame.size)
                spin(0.3)
                return (panel, view)
            }
            for dark in [false, true] {
                f.model.colorScheme = dark ? .dark : .light
                let suffix = dark ? "dark" : "light"
                for (tab, name) in [(f.model.tabs[0], "todo-hover-card"), (f.model.tabs[1], "todo-hover-card-long")] {
                    var content = try XCTUnwrap(TabHoverCardLogic.content(for: tab.id, in: f.model))
                    content.session = nil
                    let card = TabHoverCardView(content: content, dark: dark, themeRecord: f.model.theme,
                                                interfaceAppearance: f.model.interfaceAppearance,
                                                onHoverCard: { _ in }, onSelectPane: { _ in }, minWidth: 251)
                    let (panel, view) = host(card.background(Color(white: dark ? 0.12 : 0.93)), dark: dark, width: 306)
                    defer { panel.close() }
                    try save(view, "\(name)-\(suffix).png")
                }
                let (panel, view) = host(WorkspaceActivityView(model: f.model).environment(\.colorScheme, dark ? .dark : .light), dark: dark, width: 300)
                defer { panel.close() }
                try save(view, "todo-fugue-activity-\(suffix).png")

                // The sidebar's Activity list (the reference app's priority view), cropped to the sidebar.
                f.model.tabStyle = .left
                f.model.sidebarVisible = true
                f.window.alphaValue = 0
                f.window.orderBack(nil)
                if !f.model.sidebarShowsActivity { f.model.toggleActivity() }
                spin(0.8)
                let root = try XCTUnwrap(f.window.contentView)
                root.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: root.bounds))
                root.cacheDisplay(in: root.bounds, to: bitmap)
                let scale = CGFloat(bitmap.pixelsWide) / root.bounds.width
                let crop = CGRect(x: 0, y: 0, width: f.model.sidebarWidth * scale, height: min(260 * scale, CGFloat(bitmap.pixelsHigh)))
                let image = try XCTUnwrap(bitmap.cgImage?.cropping(to: crop))
                try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
                    .write(to: URL(fileURLWithPath: dir).appendingPathComponent("todo-fugue-sidebar-activity-\(suffix).png"))
                f.model.toggleActivity()
            }
        }
    }
}
