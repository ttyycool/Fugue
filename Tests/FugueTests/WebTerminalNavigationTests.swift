import AppKit
import Darwin
import XCTest
import FugueCodingAgents
@testable import Fugue
import FugueTestDefaults

/// Owner workspace navigation in the web terminal, over real sockets: only the owner's writable
/// workspace session may list, switch and create sessions and tabs.
@MainActor
final class WebTerminalNavigationTests: XCTestCase {
    private var originalShell: String?
    private var defaults: UserDefaults!
    private var suite: String!
    private var models: [WorkspaceModel] = []
    private var server: FeishuWebTerminalServer!
    private var allowed = true

    override func setUp() async throws {
        _ = NSApplication.shared
        originalShell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        suite = TestDefaults.name("FugueWebNav-" + UUID().uuidString)
        defaults = TestDefaults.suite(suite)!
        let first = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        first.newTab(cwd: "/tmp", label: "Second")
        let second = first.createSession(name: "Docs", cwd: "/tmp", startShell: true, select: false)
        models = [first, second]
        server = FeishuWebTerminalServer { [weak self] id in
            guard let self else { return nil }
            for model in self.models where !model.isClosed {
                if let pane = model.panes[id], !pane.isClosed { return (pane: pane, title: "pane") }
            }
            return nil
        }
        server.navigator = FeishuWebTerminalNavigator(
            tree: { [weak self] current in
                guard let self, self.allowed else { return nil }
                return WebTerminalWorkspace(models: self.models).tree(current: current)
            },
            perform: { [weak self] current, origin, request in
                guard let self, self.allowed else { return .failure("forbidden", status: 403) }
                return WebTerminalWorkspace(models: self.models).perform(current: current, origin: origin, request: request)
            })
        try server.start(bindAddress: "127.0.0.1")
    }

    override func tearDown() async throws {
        server.stop()
        models.forEach { $0.closeAll() }
        models = []
        if let originalShell { setenv("SHELL", originalShell, 1) } else { unsetenv("SHELL") }
        defaults.removeTestSuite(named: suite)
    }

    // MARK: - HTTP over a socket, off the main thread (the server hops to the main actor)

    private struct Response {
        let status: Int
        let headers: String
        let body: String
        var json: [String: Any] { (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? [String: Any] ?? [:] }
    }

    private func request(_ method: String, _ path: String, headers: [String: String] = [:], body: String? = nil) -> Response {
        let port = server.port
        var lines = ["\(method) \(path) HTTP/1.1", "Host: 127.0.0.1:\(port)"]
        for (key, value) in headers { lines.append("\(key): \(value)") }
        if let body { lines.append("Content-Type: application/json"); lines.append("Content-Length: \(body.utf8.count)") }
        let raw = lines.joined(separator: "\r\n") + "\r\n\r\n" + (body ?? "")
        var result: Data?
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            defer { close(fd); done.signal() }
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            inet_pton(AF_INET, "127.0.0.1", &address.sin_addr)
            let connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            guard connected == 0 else { return }
            var timeout = timeval(tv_sec: 8, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            _ = raw.withCString { write(fd, $0, strlen($0)) }
            var data = Data(), buffer = [UInt8](repeating: 0, count: 65536)
            while true {
                let count = read(fd, &buffer, buffer.count)
                if count <= 0 { break }
                data.append(contentsOf: buffer.prefix(count))
            }
            result = data
        }
        while done.wait(timeout: .now()) == .timedOut { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        let text = String(decoding: result ?? Data(), as: UTF8.self)
        let parts = text.components(separatedBy: "\r\n\r\n")
        let head = parts.first ?? ""
        let status = Int(head.split(separator: " ").dropFirst().first ?? "") ?? 0
        return Response(status: status, headers: head, body: parts.dropFirst().joined(separator: "\r\n\r\n"))
    }

    private func path(_ pane: UUID) -> String { "/s/" + pane.uuidString.lowercased() }
    private func query(of url: String) -> String { URLComponents(string: url)!.percentEncodedQuery! }

    /// The token the page uses for `/nav`, or "" when the page offers no navigation.
    private func navToken(in page: Response) -> String {
        guard let range = page.body.range(of: #"var NAV="([^"]*)";"#, options: .regularExpression) else { return "<missing>" }
        return String(page.body[range].dropFirst("var NAV=\"".count).dropLast(2))
    }

    private var firstPane: UUID { models[0].tabs[0].focused }
    private var secondTabPane: UUID { models[0].tabs[1].focused }
    private var otherSessionPane: UUID { models[1].tabs[0].focused }

    private func ownerSession() throws -> String {
        let link = try XCTUnwrap(server.issueOneTimeTicketLink(paneID: firstPane, writable: true, workspace: true))
        let page = request("GET", path(firstPane) + "?" + query(of: link.url))
        XCTAssertEqual(page.status, 200)
        let token = navToken(in: page)
        XCTAssertFalse(token.isEmpty)
        return token
    }

    // MARK: - Tests

    func testOwnerWorkspaceSessionListsEverySessionAndTab() throws {
        let token = try ownerSession()
        let reply = request("GET", path(firstPane) + "/nav", headers: ["X-Fugue-Token": token])
        XCTAssertEqual(reply.status, 200, reply.body)
        let tree = try XCTUnwrap(reply.json["tree"] as? [String: Any])
        let sessions = try XCTUnwrap(tree["sessions"] as? [[String: Any]])
        XCTAssertEqual(sessions.map { ($0["tabs"] as? [Any])?.count }, [2, 1])
        XCTAssertEqual(sessions[1]["name"] as? String, "Docs")
        let current = try XCTUnwrap(tree["current"] as? [String: String])
        XCTAssertEqual(current["tab"], models[0].tabs[0].id.uuidString.lowercased())
        XCTAssertEqual((tree["launch"] as? [[String: Any]])?.first?["id"] as? String, "shell")
    }

    func testOnlyTheOwnersWorkspaceSessionMayNavigate() throws {
        // A writable link that is not the owner's workspace link, and a read-only link.
        let paneLink = try XCTUnwrap(server.issueOneTimeTicketLink(paneID: firstPane, writable: true))
        let panePage = request("GET", path(firstPane) + "?" + query(of: paneLink.url))
        XCTAssertEqual(panePage.status, 200)
        XCTAssertEqual(navToken(in: panePage), "", "No drawer without the workspace flag")
        let paneToken = try XCTUnwrap(panePage.body.range(of: #"_wbWsQuery="\?token=[^"]+""#, options: .regularExpression)
            .map { String(panePage.body[$0].dropFirst(#"_wbWsQuery="?token="#.count).dropLast()) })
        XCTAssertEqual(request("GET", path(firstPane) + "/nav", headers: ["X-Fugue-Token": paneToken]).status, 403)
        XCTAssertEqual(request("GET", path(secondTabPane) + "?token=" + paneToken).status, 403, "A pane token stays on its pane")

        let viewLink = try XCTUnwrap(server.issueLink(paneID: firstPane, writable: false))
        let viewToken = String(query(of: viewLink.url).dropFirst("viewToken=".count))
        XCTAssertEqual(navToken(in: request("GET", path(firstPane) + "?viewToken=" + viewToken)), "")
        XCTAssertEqual(request("GET", path(firstPane) + "/nav", headers: ["X-Fugue-Token": viewToken]).status, 403)

        // A read-only workspace request is never honoured.
        let readOnly = try XCTUnwrap(server.issueOneTimeTicketLink(paneID: firstPane, writable: false, workspace: true))
        XCTAssertEqual(navToken(in: request("GET", path(firstPane) + "?" + query(of: readOnly.url))), "")

        let token = try ownerSession()
        XCTAssertEqual(request("GET", path(firstPane) + "/nav").status, 403, "No header token")
        XCTAssertEqual(request("GET", path(firstPane) + "/nav", headers: ["Cookie": "fugue_wt_x=" + token]).status, 403)
        XCTAssertEqual(request("POST", path(firstPane) + "/nav", headers: ["X-Fugue-Token": token, "Origin": "http://evil.example"],
                               body: #"{"action":"open","pane":"\#(secondTabPane.uuidString)"}"#).status, 403)
        XCTAssertEqual(request("GET", path(firstPane) + "/nav", headers: ["X-Fugue-Token": token, "Origin": "http://127.0.0.1:\(server.port)"]).status, 200)

        allowed = false
        XCTAssertEqual(request("GET", path(firstPane) + "/nav", headers: ["X-Fugue-Token": token]).status, 403)
        XCTAssertEqual(request("POST", path(firstPane) + "/nav", headers: ["X-Fugue-Token": token],
                               body: #"{"action":"newSession"}"#).status, 403)
        XCTAssertEqual(models.count, 2)
    }

    func testSwitchingUsesASingleUseTicketIntoTheSameSession() throws {
        let token = try ownerSession()
        let reply = request("POST", path(firstPane) + "/nav", headers: ["X-Fugue-Token": token],
                            body: #"{"action":"open","pane":"\#(otherSessionPane.uuidString)"}"#)
        XCTAssertEqual(reply.status, 200, reply.body)
        XCTAssertEqual(reply.json["pane"] as? String, otherSessionPane.uuidString.lowercased())
        let ticket = try XCTUnwrap(reply.json["ticket"] as? String)
        let opened = request("GET", path(otherSessionPane) + "?ticket=" + ticket)
        XCTAssertEqual(opened.status, 200)
        XCTAssertEqual(navToken(in: opened), token, "The session continues; no new token per switch")
        XCTAssertTrue(opened.headers.contains("Set-Cookie: fugue_wt_"), "A reload of the stripped URL uses the cookie")
        XCTAssertEqual(request("GET", path(otherSessionPane) + "?ticket=" + ticket).status, 403, "Tickets are single-use")
        XCTAssertEqual(request("GET", path(secondTabPane) + "?ticket=" + ticket).status, 403)
        XCTAssertEqual(request("GET", path(secondTabPane) + "?token=" + token).status, 200, "The workspace token opens any pane")

        XCTAssertEqual(request("POST", path(firstPane) + "/nav", headers: ["X-Fugue-Token": token],
                               body: #"{"action":"open","pane":"\#(UUID().uuidString)"}"#).status, 409)

        // Ending the topic the link came from (unbind or exit revokes its pane) ends the session too.
        server.revoke(paneID: firstPane)
        XCTAssertEqual(request("GET", path(otherSessionPane) + "/nav", headers: ["X-Fugue-Token": token]).status, 403)
        XCTAssertEqual(request("GET", path(otherSessionPane) + "?token=" + token).status, 403)
    }

    /// "Skip permission prompts for agents started from the web terminal" is gone and fixed off:
    /// every agent starts by its plain command, with its permission prompts, and the drawer marks none.
    func testAgentsStartWithTheirPermissionPromptsAndNoneIsMarked() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-nav-home-" + UUID().uuidString)
        for folder in [".claude", ".codex", ".cursor", ".gemini/antigravity-cli", ".trae/cli"] {
            try FileManager.default.createDirectory(at: home.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: home) }
        let workspace = WebTerminalWorkspace(models: models, homeDirectory: home)
        let commands = Dictionary(uniqueKeysWithValues: workspace.launchOptions.map { ($0.id, $0.command ?? "") })
        XCTAssertEqual(commands, [
            "shell": "",
            "claude": "claude",
            "codex": "codex",
            "agy": "agy",
            "cursor": "cursor-agent",
            "traex": "traex"
        ])
        for agent in [CodingAgent.claude, .codex, .agy, .cursor, .traex] {
            let command = try XCTUnwrap(commands[agent.rawValue])
            for flag in try XCTUnwrap(agent.permissionBypassArguments) {
                XCTAssertFalse(command.contains(flag), "\(agent.rawValue) is not started with \(flag)")
            }
        }

        let tree = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(workspace.tree(current: firstPane))) as? [String: Any])
        let launch = try XCTUnwrap(tree["launch"] as? [[String: Any]])
        XCTAssertEqual(launch.count, 6)
        XCTAssertTrue(launch.allSatisfy { $0["yolo"] as? Bool == false }, "The drawer marks no launch as one without prompts")
    }

    /// A preference an earlier build stored on is read past and not saved again.
    func testAStoredSkipPermissionsPreferenceIsReadPastAndDropped() throws {
        var stored = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(FeishuBridgePreferences.standard)) as? [String: Any])
        XCTAssertNil(stored["webTerminalAgentsSkipPermissions"])
        stored["webTerminalAgentsSkipPermissions"] = true
        stored["allowGuestReadOnlyWebTerminal"] = true
        let decoded = try JSONDecoder().decode(FeishuBridgePreferences.self, from: JSONSerialization.data(withJSONObject: stored))
        var expected = FeishuBridgePreferences.standard
        expected.allowGuestReadOnlyWebTerminal = true
        XCTAssertEqual(decoded, expected)
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as? [String: Any])
        XCTAssertNil(saved["webTerminalAgentsSkipPermissions"])
        XCTAssertTrue(FeishuBridgePreferences.retiredKeys.contains("webTerminalAgentsSkipPermissions"))
    }

    private func perform(_ json: String, current: UUID? = nil, origin: UUID? = nil) -> FeishuWebTerminalNavigationOutcome {
        WebTerminalWorkspace(models: models).perform(current: current ?? firstPane, origin: origin, request: Data(json.utf8))
    }

    func testClosingAnIdleTabHappensAtOnceAndBusyOnesAskFirst() throws {
        // An idle shell tab closes without a question.
        let idleTab = models[0].tabs[1].id
        XCTAssertEqual(perform(#"{"action":"closeTab","tab":"\#(idleTab.uuidString)"}"#), .init())
        XCTAssertFalse(models[0].tabs.contains { $0.id == idleTab })

        // A tab running a program names it and closes only once confirmed.
        let busy = try XCTUnwrap(models[0].newTab(cwd: "/tmp", command: TerminalLaunchCommand(arguments: ["/bin/sleep", "30"]), focus: false))
        let busyTab = try XCTUnwrap(models[0].tabs.first { $0.paneIDs.contains(busy.id) }).id
        let ask = perform(#"{"action":"closeTab","tab":"\#(busyTab.uuidString)"}"#)
        XCTAssertEqual(ask.error, "confirm")
        XCTAssertEqual(ask.confirmation?.programs.map(\.state), ["running"])
        XCTAssertEqual(ask.confirmation?.endsWebSession, false)
        XCTAssertTrue(models[0].tabs.contains { $0.id == busyTab })
        XCTAssertEqual(perform(#"{"action":"closeTab","tab":"\#(busyTab.uuidString)","confirm":true}"#).error, nil)
        XCTAssertFalse(models[0].tabs.contains { $0.id == busyTab })
        XCTAssertTrue(busy.isClosed)
    }

    func testClosingTheTabTheWebSessionCameFromWarnsAndMovesThePage() throws {
        let originTab = models[0].tabs[0]
        let ask = perform(#"{"action":"closeTab","tab":"\#(originTab.id.uuidString)"}"#, origin: firstPane)
        XCTAssertEqual(ask.confirmation?.endsWebSession, true)
        let viewed = firstPane
        let closed = perform(#"{"action":"closeTab","tab":"\#(originTab.id.uuidString)","confirm":true}"#, current: viewed, origin: viewed)
        XCTAssertNil(closed.error)
        XCTAssertEqual(closed.openPane, models[0].tabs.first?.focused, "The page moves to a tab that is still open")
    }

    func testSessionsAlwaysConfirmAndTheLastOneNeverCloses() throws {
        let docs = models[1]
        let ask = perform(#"{"action":"closeSession","session":"\#(docs.controlID.uuidString)"}"#)
        XCTAssertEqual(ask.error, "confirm")
        XCTAssertEqual(ask.confirmation?.tabCount, 1)
        XCTAssertFalse(docs.isClosed)
        XCTAssertNil(perform(#"{"action":"closeSession","session":"\#(docs.controlID.uuidString)","confirm":true}"#).error)
        XCTAssertTrue(docs.isClosed)

        let remaining = models[0]
        XCTAssertEqual(perform(#"{"action":"closeSession","session":"\#(remaining.controlID.uuidString)","confirm":true}"#).error, "last")
        XCTAssertNil(perform(#"{"action":"closeTab","tab":"\#(remaining.tabs[1].id.uuidString)","confirm":true}"#).error)
        XCTAssertEqual(remaining.tabs.count, 1)
        XCTAssertEqual(perform(#"{"action":"closeTab","tab":"\#(remaining.tabs[0].id.uuidString)","confirm":true}"#).error, "last",
                       "Closing the very last tab would quit Fugue")
        XCTAssertFalse(remaining.isClosed)
    }

    func testCloseConfirmationReachesThePageAsJSON() throws {
        let token = try ownerSession()
        let reply = request("POST", path(secondTabPane) + "/nav", headers: ["X-Fugue-Token": token],
                            body: #"{"action":"closeTab","tab":"\#(models[0].tabs[0].id.uuidString)"}"#)
        XCTAssertEqual(reply.status, 409)
        XCTAssertEqual(reply.json["error"] as? String, "confirm")
        let confirm = try XCTUnwrap(reply.json["confirm"] as? [String: Any])
        XCTAssertEqual(confirm["endsWebSession"] as? Bool, true, "The server knows which pane the session came from")
        XCTAssertEqual(confirm["tabs"] as? Int, 1)
    }

    func testPagesUseFuguesIconAsTheirTabIcon() throws {
        XCTAssertTrue(FeishuWebTerminalIcon.dataURI.hasPrefix("data:image/svg+xml,"))
        XCTAssertLessThan(FeishuWebTerminalIcon.dataURI.utf8.count, 1024, "Inline SVG favicon must stay compact")
        let link = try XCTUnwrap(server.issueLink(paneID: firstPane, writable: false))
        let page = request("GET", path(firstPane) + "?" + query(of: link.url))
        XCTAssertTrue(page.body.contains(#"<link rel="icon" type="image/svg+xml" href="\#(FeishuWebTerminalIcon.dataURI)">"#))
        XCTAssertFalse(page.body.contains("__FAVICON__"))
        let error = request("GET", path(UUID()))
        XCTAssertEqual(error.status, 403)
        XCTAssertTrue(error.body.contains(FeishuWebTerminalIcon.dataURI), "Error pages too")
    }

    func testOnlyTheRecordedOwnerIdentityMayStartAWorkspaceSession() {
        let coordinator = FeishuBridgeCoordinator(defaults: defaults)
        defer { coordinator.stop() }
        XCTAssertFalse(coordinator.isVerifiedOwner(openID: ""), "An unpaired bridge has no owner to verify")
        XCTAssertFalse(coordinator.isVerifiedOwner(openID: "ou_someone"))
        coordinator.updatePreferences { $0.ownerOpenID = "ou_owner" }
        XCTAssertTrue(coordinator.isVerifiedOwner(openID: "ou_owner"))
        XCTAssertFalse(coordinator.isVerifiedOwner(openID: "ou_someone"))
        XCTAssertFalse(coordinator.isVerifiedOwner(openID: ""), "A card action without an operator is not the owner")
    }

    func testTurningRemoteControlOffEndsWorkspaceSessions() throws {
        let token = try ownerSession()
        let paneLink = try XCTUnwrap(server.issueLink(paneID: firstPane, writable: true))
        server.revokeWorkspaceSessions()
        XCTAssertEqual(request("GET", path(otherSessionPane) + "?token=" + token).status, 403)
        XCTAssertEqual(request("GET", path(firstPane) + "/nav", headers: ["X-Fugue-Token": token]).status, 403)
        XCTAssertEqual(request("GET", path(firstPane) + "?" + query(of: paneLink.url)).status, 200, "Pane links are not affected")
    }

    func testNewTabAndSessionStartInTheBackgroundAndOpenOnTheWeb() throws {
        let token = try ownerSession()
        let docs = models[1]
        let selectedBefore = (models[0].selectedTab, docs.selectedTab)
        let tab = request("POST", path(firstPane) + "/nav", headers: ["X-Fugue-Token": token],
                          body: #"{"action":"newTab","session":"\#(docs.controlID.uuidString)","launch":"shell"}"#)
        XCTAssertEqual(tab.status, 200, tab.body)
        let created = try XCTUnwrap((tab.json["pane"] as? String).flatMap(UUID.init(uuidString:)))
        XCTAssertEqual(docs.tabs.count, 2)
        XCTAssertNotNil(docs.panes[created])
        XCTAssertEqual(docs.selectedTab, selectedBefore.1, "The Mac keeps showing the tab it showed")
        XCTAssertEqual(models[0].selectedTab, selectedBefore.0)

        XCTAssertEqual(request("POST", path(firstPane) + "/nav", headers: ["X-Fugue-Token": token],
                               body: #"{"action":"newTab","session":"\#(docs.controlID.uuidString)","launch":"rm -rf /"}"#).status, 400)

        let session = request("POST", path(firstPane) + "/nav", headers: ["X-Fugue-Token": token], body: #"{"action":"newSession"}"#)
        XCTAssertEqual(session.status, 200, session.body)
        let sessions = models[0].sessionStore.sessions
        XCTAssertEqual(sessions.count, 3)
        let added = try XCTUnwrap(sessions.last)
        models.append(added)
        XCTAssertEqual((session.json["pane"] as? String).flatMap(UUID.init(uuidString:)), added.tabs.first?.focused)
    }

    func testAgentLaunchIsTypedAtTheNewShellsFirstPrompt() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-nav-home-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let workspace = WebTerminalWorkspace(models: models, homeDirectory: home)
        XCTAssertEqual(workspace.launchOptions.map(\.id), ["shell", "claude"], "Only installed agents are offered")
        let outcome = workspace.perform(current: firstPane, request: Data(#"{"action":"newTab","session":"\#(models[0].controlID.uuidString)","launch":"claude"}"#.utf8))
        let pane = try XCTUnwrap(outcome.openPane.flatMap { models[0].panes[$0] })
        XCTAssertTrue(pane.hasPendingFirstPromptInput)
        XCTAssertEqual(workspace.perform(current: firstPane, request: Data(#"{"action":"newSession","launch":"codex"}"#.utf8)).status, 400)
    }

    func testAgentAvailabilityLookupIsCachedAcrossNavPollsWithinTTL() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-nav-cache-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: home)
            WebTerminalWorkspace.installedAgentsFileExists = { FileManager.default.fileExists(atPath: $0) }
            WebTerminalWorkspace.installedAgentsCacheTTL = 20.0
            WebTerminalWorkspace.invalidateInstalledAgentsCache()
        }

        WebTerminalWorkspace.invalidateInstalledAgentsCache()
        WebTerminalWorkspace.installedAgentsCacheTTL = 20.0
        var statCalls = 0
        WebTerminalWorkspace.installedAgentsFileExists = { path in
            statCalls += 1
            return FileManager.default.fileExists(atPath: path)
        }

        let first = WebTerminalWorkspace(models: models, homeDirectory: home)
        XCTAssertEqual(first.launchOptions.map(\.id), ["shell", "claude"])
        let initialStats = statCalls
        XCTAssertGreaterThan(initialStats, 0)

        // Repeated /nav polls reuse the cached installed-agent list with 0 extra stat() calls.
        for _ in 0..<5 {
            let poll = WebTerminalWorkspace(models: models, homeDirectory: home)
            XCTAssertNotNil(poll.tree(current: firstPane))
        }
        XCTAssertEqual(statCalls, initialStats, "Expected cached agent availability lookup within TTL")

        // After TTL expiry (or cache invalidation), newly installed agents are detected cleanly.
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".codex"), withIntermediateDirectories: true)
        WebTerminalWorkspace.invalidateInstalledAgentsCache()
        let refreshed = WebTerminalWorkspace(models: models, homeDirectory: home)
        XCTAssertEqual(refreshed.launchOptions.map(\.id), ["shell", "claude", "codex"])
        XCTAssertGreaterThan(statCalls, initialStats)
    }

    func testSplitPaneResizeDividerAndClosePaneExposeRecursiveLayoutTreeOverNavAPI() throws {
        let originPane = firstPane
        let token = try ownerSession()

        // 1. Split originPane right (columns) over HTTP POST /nav -> returns focusPane (no page redirect)
        let splitRight = request(
            "POST",
            path(originPane) + "/nav",
            headers: ["X-Fugue-Token": token],
            body: #"{"action":"splitPane","pane":"\#(originPane.uuidString)","axis":"columns"}"#
        )
        XCTAssertEqual(splitRight.status, 200, splitRight.body)
        XCTAssertNil(splitRight.json["ticket"], "In-tab split must not force full-page ticket redirect")
        let rightPaneStr = try XCTUnwrap(splitRight.json["focusPane"] as? String)
        let rightPaneID = try XCTUnwrap(UUID(uuidString: rightPaneStr))

        // 2. Split the right pane down (rows) -> nested split layout tree
        let splitDown = request(
            "POST",
            path(originPane) + "/nav",
            headers: ["X-Fugue-Token": token],
            body: #"{"action":"splitPane","pane":"\#(rightPaneID.uuidString)","axis":"rows"}"#
        )
        XCTAssertEqual(splitDown.status, 200, splitDown.body)
        let bottomRightStr = try XCTUnwrap(splitDown.json["focusPane"] as? String)
        let bottomRightID = try XCTUnwrap(UUID(uuidString: bottomRightStr))

        // 3. GET /nav returns recursive layout tree with axes, ratios, and divider IDs
        let treeResp = request("GET", path(originPane) + "/nav", headers: ["X-Fugue-Token": token])
        XCTAssertEqual(treeResp.status, 200)
        let tree = try XCTUnwrap(treeResp.json["tree"] as? [String: Any])
        let sessions = try XCTUnwrap(tree["sessions"] as? [[String: Any]])
        let firstTabs = try XCTUnwrap(sessions.first?["tabs"] as? [[String: Any]])
        let tab0 = try XCTUnwrap(firstTabs.first)
        let rootLayout = try XCTUnwrap(tab0["layout"] as? [String: Any])
        XCTAssertEqual(rootLayout["type"] as? String, "split")
        XCTAssertEqual(rootLayout["axis"] as? String, "columns")
        let rootDividerID = try XCTUnwrap(rootLayout["id"] as? String)
        let firstBranch = try XCTUnwrap(rootLayout["first"] as? [String: Any])
        XCTAssertEqual(firstBranch["pane"] as? String, originPane.uuidString.lowercased())
        let secondBranch = try XCTUnwrap(rootLayout["second"] as? [String: Any])
        XCTAssertEqual(secondBranch["type"] as? String, "split")
        XCTAssertEqual(secondBranch["axis"] as? String, "rows")

        // 4. Resize root divider to 0.35 via POST /nav -> persists into WorkspaceModel & /nav JSON
        let resizeResp = request(
            "POST",
            path(originPane) + "/nav",
            headers: ["X-Fugue-Token": token],
            body: #"{"action":"resizeDivider","divider":"\#(rootDividerID)","ratio":0.35}"#
        )
        XCTAssertEqual(resizeResp.status, 200, resizeResp.body)
        let afterResize = request("GET", path(originPane) + "/nav", headers: ["X-Fugue-Token": token])
        let updatedRoot = try XCTUnwrap((((afterResize.json["tree"] as? [String: Any])?["sessions"] as? [[String: Any]])?.first?["tabs"] as? [[String: Any]])?.first?["layout"] as? [String: Any])
        XCTAssertEqual(try XCTUnwrap(updatedRoot["ratio"] as? Double), 0.35, accuracy: 0.01)

        // 5. Close sibling pane -> collapses right split cleanly without closing tab or redirecting primary page
        let closeBottom = request(
            "POST",
            path(originPane) + "/nav",
            headers: ["X-Fugue-Token": token],
            body: #"{"action":"closePane","pane":"\#(bottomRightID.uuidString)"}"#
        )
        XCTAssertEqual(closeBottom.status, 200, closeBottom.body)
        XCTAssertNil(closeBottom.json["ticket"])
        XCTAssertEqual(models[0].tabs[0].paneIDs.count, 2)
    }

    func testNavigationTreeIncludesProgramIconsWorkingDotsUnseenAndLaunchIcons() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-nav-icons-" + UUID().uuidString)
        for folder in [".claude", ".codex", ".cursor", ".gemini/antigravity-cli", ".trae/cli"] {
            try FileManager.default.createDirectory(at: home.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: home) }

        let first = try XCTUnwrap(models[0].panes[firstPane])
        let second = try XCTUnwrap(models[0].panes[secondTabPane])
        first.statuses["agent"] = ProgramStatus(id: "agent", state: 1, kind: 0, progress: -1, app: "claude", message: "Thinking")
        second.statuses["agent"] = ProgramStatus(id: "agent", state: 3, kind: 0, progress: -1, app: "codex", message: "Needs input")

        let data = try XCTUnwrap(WebTerminalWorkspace(models: models, homeDirectory: home).tree(current: firstPane))
        let tree = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let sessions = try XCTUnwrap(tree["sessions"] as? [[String: Any]])
        let tabs = try XCTUnwrap(sessions.first?["tabs"] as? [[String: Any]])
        let tab0 = try XCTUnwrap(tabs.first)
        let tab1 = try XCTUnwrap(tabs.dropFirst().first)

        XCTAssertEqual(tab0["icons"] as? [String], ["terminal"])
        XCTAssertEqual(tab0["working"] as? Bool, true)
        let tab0Pane = try XCTUnwrap((tab0["panes"] as? [[String: Any]])?.first)
        XCTAssertEqual(tab0Pane["icon"] as? String, "terminal")
        XCTAssertEqual(tab0Pane["working"] as? Bool, true)

        XCTAssertEqual(tab1["working"] as? Bool, false)
        XCTAssertEqual(tab1["unseen"] as? String, "blocked")
        let tab1Pane = try XCTUnwrap((tab1["panes"] as? [[String: Any]])?.first)
        XCTAssertEqual(tab1Pane["unseen"] as? String, "blocked")

        let launch = try XCTUnwrap(tree["launch"] as? [[String: Any]])
        let launchIcons = Dictionary(uniqueKeysWithValues: launch.compactMap { entry -> (String, String)? in
            guard let id = entry["id"] as? String, let icon = entry["icon"] as? String else { return nil }
            return (id, icon)
        })
        XCTAssertEqual(launchIcons["shell"], "terminal")
        XCTAssertEqual(launchIcons["claude"], "claude")
        XCTAssertEqual(launchIcons["codex"], "codex")
        XCTAssertEqual(launchIcons["agy"], "antigravity")
        XCTAssertEqual(launchIcons["cursor"], "cursor")
        XCTAssertEqual(launchIcons["traex"], "trae")
    }
}
