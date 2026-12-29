import AppKit
import Foundation
import XCTest
@testable import Fugue
import FugueTestDefaults

final class RemoteHostTests: XCTestCase {
    func testAddressParsingSSH() throws {
        let explicit = try ParsedRemoteHostAddress.parse("ssh://devbox.qa@192.0.2.22").get()
        XCTAssertEqual(explicit.kind, .ssh)
        XCTAssertEqual(explicit.normalizedAddress, "ssh://devbox.qa@192.0.2.22")
        XCTAssertEqual(explicit.sshTarget, "devbox.qa@192.0.2.22")
        XCTAssertEqual(explicit.displayHost, "192.0.2.22")
        XCTAssertNil(explicit.sshPort)

        let withPort = try ParsedRemoteHostAddress.parse("ssh://dev@192.0.2.22:2222").get()
        XCTAssertEqual(withPort.kind, .ssh)
        XCTAssertEqual(withPort.normalizedAddress, "ssh://dev@192.0.2.22:2222")
        XCTAssertEqual(withPort.sshTarget, "dev@192.0.2.22")
        XCTAssertEqual(withPort.sshPort, 2222)

        let shorthand = try ParsedRemoteHostAddress.parse("devbox.qa@192.0.2.22").get()
        XCTAssertEqual(shorthand.kind, .ssh)
        XCTAssertEqual(shorthand.normalizedAddress, "ssh://devbox.qa@192.0.2.22")
        XCTAssertEqual(shorthand.sshTarget, "devbox.qa@192.0.2.22")
    }

    func testAddressParsingHTTPAndMobileURL() throws {
        let http = try ParsedRemoteHostAddress.parse("http://192.0.2.22:17777").get()
        XCTAssertEqual(http.kind, .http)
        XCTAssertEqual(http.normalizedAddress, "http://192.0.2.22:17777")
        XCTAssertEqual(http.wsURL?.absoluteString, "ws://192.0.2.22:17777/v1/ws")
        XCTAssertEqual(http.displayHost, "192.0.2.22:17777")
        XCTAssertNil(http.extractedToken)

        let mobile = try ParsedRemoteHostAddress.parse("http://192.0.2.22:17777/mobile?token=abc123").get()
        XCTAssertEqual(mobile.kind, .http)
        XCTAssertEqual(mobile.normalizedAddress, "http://192.0.2.22:17777")
        XCTAssertEqual(mobile.wsURL?.absoluteString, "ws://192.0.2.22:17777/v1/ws")
        XCTAssertEqual(mobile.extractedToken, "abc123")

        let https = try ParsedRemoteHostAddress.parse("https://fugue.example.com").get()
        XCTAssertEqual(https.kind, .https)
        XCTAssertEqual(https.normalizedAddress, "https://fugue.example.com")
        XCTAssertEqual(https.wsURL?.absoluteString, "wss://fugue.example.com/v1/ws")

        let relayMobile = try ParsedRemoteHostAddress.parse("http://192.0.2.22:8765/t/win-12345678/mobile?token=tok99").get()
        XCTAssertEqual(relayMobile.kind, .http)
        XCTAssertTrue(relayMobile.isRelayed)
        XCTAssertEqual(relayMobile.relayTunnelID, "win-12345678")
        XCTAssertEqual(relayMobile.normalizedAddress, "http://192.0.2.22:8765/t/win-12345678")
        XCTAssertEqual(relayMobile.wsURL?.absoluteString, "ws://192.0.2.22:8765/t/win-12345678/v1/ws")
        XCTAssertEqual(relayMobile.displayHost, "win-12345678")
        XCTAssertEqual(relayMobile.extractedToken, "tok99")

        let relayHttps = try ParsedRemoteHostAddress.parse("https://relay.example.com/sub/t/mac_abcdef12").get()
        XCTAssertEqual(relayHttps.kind, .https)
        XCTAssertTrue(relayHttps.isRelayed)
        XCTAssertEqual(relayHttps.normalizedAddress, "https://relay.example.com/sub/t/mac_abcdef12")
        XCTAssertEqual(relayHttps.wsURL?.absoluteString, "wss://relay.example.com/sub/t/mac_abcdef12/v1/ws")

        XCTAssertTrue(FugueServerClient.isDirectLANHost("100.101.102.103"))
        XCTAssertFalse(FugueServerClient.isDirectLANHost("100.1.2.3"))
    }

    func testAddressParsingErrors() {
        XCTAssertEqual(ParsedRemoteHostAddress.parse("   "), .failure(.empty))
        XCTAssertEqual(ParsedRemoteHostAddress.parse("ssh://user@host extra"), .failure(.containsWhitespace))
        XCTAssertEqual(ParsedRemoteHostAddress.parse("http://"), .failure(.invalidURL))
        XCTAssertEqual(ParsedRemoteHostAddress.parse("not-an-address"), .failure(.invalidAddress("not-an-address")))
    }

    func testAddressParsingUnixSocketAndBareHostPort() throws {
        let sock = try ParsedRemoteHostAddress.parse("/tmp/fugue-501/server.sock").get()
        XCTAssertEqual(sock.kind, .unixSocket)
        XCTAssertEqual(sock.normalizedAddress, "/tmp/fugue-501/server.sock")
        XCTAssertEqual(sock.socketPath, "/tmp/fugue-501/server.sock")
        XCTAssertEqual(sock.displayHost, "fugue-501")

        let bare = try ParsedRemoteHostAddress.parse("192.0.2.22:17777").get()
        XCTAssertEqual(bare.kind, .http)
        XCTAssertEqual(bare.normalizedAddress, "http://192.0.2.22:17777")
        XCTAssertEqual(bare.wsURL?.absoluteString, "ws://192.0.2.22:17777/v1/ws")
        XCTAssertEqual(bare.displayHost, "192.0.2.22:17777")
    }

    @MainActor
    func testReferenceParityIconPalettePageAndHostFilter() {
        _ = NSApplication.shared
        // 1. Custom globe.badge.plus template symbol & SettingsIconRemote parity
        let glyph = FugueCustomSymbols.nsImage(named: FugueCustomSymbols.globeBadgePlus, pointSize: 14, weight: .regular)
        XCTAssertNotNil(glyph)
        XCTAssertEqual(glyph?.isTemplate, true)
        XCTAssertEqual(SettingsPage.remoteHosts.asset, "SettingsIconRemote")
        XCTAssertEqual(SettingsPage.remoteHosts.symbol, "globe")

        // 2. presentAddRemoteHost opens Command Palette directly on .addRemoteHost with the reference app placeholder
        let suite = TestDefaults.name("fugue-reference-remote-parity-\(UUID().uuidString)")
        let defaults = TestDefaults.suite(suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = WorkspaceModel(cwd: NSTemporaryDirectory(), defaults: defaults, startShell: false)
        defer { model.closeAll() }

        model.presentAddRemoteHost()
        XCTAssertTrue(model.showPalette)
        XCTAssertEqual(model.paletteSubpage, .addRemoteHost)
        XCTAssertEqual(PaletteSubpage.addRemoteHost.placeholder, "ssh://me@host, https://host, /sock")
        XCTAssertEqual(PaletteSubpage.addRemoteHost.chip, "Add Remote Host")

        // 3. Sidebar host filter popover logic (All / Online / Show Only / Toggle)
        let remoteID = UUID()
        let allKeys = [WorkspaceModel.SidebarHostFilter.localHostKey, remoteID.uuidString]
        XCTAssertFalse(model.isHostFiltering)
        XCTAssertTrue(model.hostFilterIncludes(remoteHostID: nil, isOnline: true))
        XCTAssertTrue(model.hostFilterIncludes(remoteHostID: remoteID, isOnline: false))

        model.sidebarHostFilter = .online
        XCTAssertTrue(model.isHostFiltering)
        XCTAssertTrue(model.hostFilterIncludes(remoteHostID: nil, isOnline: true))
        XCTAssertFalse(model.hostFilterIncludes(remoteHostID: remoteID, isOnline: false))

        model.selectOnlyHostInFilter(remoteID.uuidString)
        XCTAssertFalse(model.hostFilterIncludes(remoteHostID: nil, isOnline: true))
        XCTAssertTrue(model.hostFilterIncludes(remoteHostID: remoteID, isOnline: true))

        model.toggleHostInFilter(WorkspaceModel.SidebarHostFilter.localHostKey, allHostKeys: allKeys)
        XCTAssertEqual(model.sidebarHostFilter, .all)
    }

    @MainActor
    func testRemoteHostMenusFilterAndSessionPopup() {
        _ = NSApplication.shared
        let suite = TestDefaults.name("fugue-remote-host-ui-\(UUID().uuidString)")
        let defaults = TestDefaults.suite(suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = WorkspaceSessionStore()
        let localModel = WorkspaceModel(cwd: NSTemporaryDirectory(), defaults: defaults, startShell: false, sessionStore: store)
        let remoteHostID = UUID()
        let remoteModel = WorkspaceModel(cwd: "/home/dev", defaults: defaults, startShell: false, sessionStore: store)
        remoteModel.remoteHostID = remoteHostID
        remoteModel.remoteHostName = "devbox-218"
        _ = try? remoteModel.setWorkspaceName("linux-work")
        defer {
            localModel.closeAll()
            remoteModel.closeAll()
        }

        // Sidebar background menu includes Add Remote Host… right after New Session (Build 1758/1853 parity)
        let bgMenu = WorkspaceContextMenuBuilder.makeSidebarBackgroundMenu(model: localModel)
        let bgTitles = bgMenu.items.map { $0.isSeparatorItem ? "---" : $0.title }
        if let newSessionIdx = bgTitles.firstIndex(of: "New Session") {
            XCTAssertEqual(bgTitles[newSessionIdx + 1], "Add Remote Host…")
        } else {
            XCTFail("Missing New Session in sidebar background menu")
        }

        // Remote session group header menu offers host actions
        let remoteHeaderMenu = WorkspaceContextMenuBuilder.makeGroupHeaderMenu(model: localModel, sessionID: remoteModel.controlID)
        let headerTitles = remoteHeaderMenu.items.map(\.title)
        XCTAssertTrue(headerTitles.contains(where: { $0.contains("devbox-218") }))
        XCTAssertTrue(headerTitles.contains("Edit Host…"))
        XCTAssertTrue(headerTitles.contains("Disconnect Host"))
        XCTAssertTrue(headerTitles.contains("Remove Host"))

        // Filter Hosts matches by remoteHostName
        if let tab = remoteModel.tabs.first {
            XCTAssertTrue(remoteModel.sidebarTabMatchesFilter(tab, query: "devbox-218", activityOnly: false))
            XCTAssertFalse(localModel.tabs.first.map { localModel.sidebarTabMatchesFilter($0, query: "devbox-218", activityOnly: false) } ?? false)
        }

        // Session switcher popup matches by remoteHostName and carries it on the row
        let popup = WorkspaceSessionPopupLogic.rows(query: "devbox-218", current: localModel, workspaces: [localModel, remoteModel])
        XCTAssertEqual(popup.rows.count, 2) // existing remote session + "Create devbox-218"
        if case .existing(_, let name, _, _, _, let hostName) = popup.rows[0].kind {
            XCTAssertEqual(name, "linux-work")
            XCTAssertEqual(hostName, "devbox-218")
        } else {
            XCTFail("Expected existing remote session row")
        }
    }

    @MainActor
    func testNewSessionOnHostPalettePageAndHostCollapse() {
        let suite = TestDefaults.name("fugue-new-session-host-\(UUID().uuidString.prefix(8))")
        let defaults = TestDefaults.suite(suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = WorkspaceSessionStore()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false, sessionStore: store)
        defer { model.detachAll() }

        XCTAssertEqual(PaletteSubpage.newSessionOnHost.chip, "New Session on Host")
        XCTAssertEqual(PaletteSubpage.newSessionOnHost.placeholder, "Choose a host")
        XCTAssertEqual(PaletteSubpage.editRemoteHost.chip, "Edit Remote Host")
        XCTAssertEqual(PaletteSubpage.editRemoteHost.placeholder, "Choose a host")

        model.showSidebarNewSessionHostPopover = true
        model.presentNewSessionHostPage()
        XCTAssertTrue(model.showPalette)
        XCTAssertEqual(model.paletteSubpage, .newSessionOnHost)
        XCTAssertFalse(model.showSidebarNewSessionHostPopover)

        // Host section collapse toggle
        let hostKey = WorkspaceModel.SidebarHostFilter.localHostKey
        XCTAssertFalse(model.isHostCollapsed(hostKey))
        model.toggleHostCollapsed(hostKey)
        XCTAssertTrue(model.isHostCollapsed(hostKey))
        model.toggleHostCollapsed(hostKey)
        XCTAssertFalse(model.isHostCollapsed(hostKey))
    }

    @MainActor
    func testUpdateHostRenamesLocallyWithoutReconnectAndRejectsDuplicates() throws {
        let suite = TestDefaults.name("fugue-edit-host-\(UUID().uuidString.prefix(8))")
        let defaults = TestDefaults.suite(suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let idA = UUID()
        let idB = UUID()
        let winAddress = "http://192.0.2.22:8765/t/win-5f4e3d2c1b0a"
        let linuxAddress = "ssh://dev@192.0.2.22"
        let initialRecords = [
            RemoteHostRecord(id: idA, label: "Win", address: winAddress, kind: .http, token: "tok-a"),
            RemoteHostRecord(id: idB, label: "Linux", address: linuxAddress, kind: .ssh, token: nil),
        ]
        defaults.set(try JSONEncoder().encode(initialRecords), forKey: "remoteHosts")

        let manager = RemoteHostManager(defaults: defaults)
        XCTAssertEqual(manager.hosts.map(\.id), [idA, idB])

        var updatedFromCallback: RemoteHostRecord?
        manager.onRemoteHostUpdated = { record in
            updatedFromCallback = record
        }

        // 1. Renaming only updates locally without reconnecting, preserving ID and order
        var renameResult: Result<RemoteHostRecord, Error>?
        manager.updateHost(
            hostID: idA,
            rawAddress: winAddress,
            token: "tok-a",
            label: "Windows Office PC"
        ) { result in
            renameResult = result
        }
        let renamed = try XCTUnwrap(renameResult).get()
        XCTAssertEqual(renamed.id, idA)
        XCTAssertEqual(renamed.displayName, "Windows Office PC")
        XCTAssertEqual(updatedFromCallback, renamed)
        XCTAssertEqual(manager.hosts.map(\.id), [idA, idB])
        XCTAssertEqual(manager.hosts.first?.displayName, "Windows Office PC")
        XCTAssertEqual(manager.state(for: idA), .disconnected(nil))

        // Verify persisted to UserDefaults
        let reloadedManager = RemoteHostManager(defaults: defaults)
        XCTAssertEqual(reloadedManager.host(withID: idA)?.displayName, "Windows Office PC")

        // 2. Empty name is rejected
        var emptyResult: Result<RemoteHostRecord, Error>?
        manager.updateHost(
            hostID: idA,
            rawAddress: winAddress,
            token: "tok-a",
            label: "   "
        ) { result in
            emptyResult = result
        }
        if case .failure(let err) = try XCTUnwrap(emptyResult) {
            XCTAssertEqual(err as? RemoteHostParseError, .emptyHostName)
        } else {
            XCTFail("Expected emptyHostName failure")
        }

        // 3. Changing address to match another saved host is rejected
        var dupResult: Result<RemoteHostRecord, Error>?
        manager.updateHost(
            hostID: idA,
            rawAddress: linuxAddress,
            token: nil,
            label: "Windows Office PC"
        ) { result in
            dupResult = result
        }
        if case .failure(let err) = try XCTUnwrap(dupResult) {
            XCTAssertEqual(err as? RemoteHostParseError, .duplicateHost)
        } else {
            XCTFail("Expected duplicateHost failure")
        }
    }

    private func runLoop(until timeout: TimeInterval, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    func testWebSocketTransportRoundtripWithAuthToken() throws {
        guard let serverBin = findBuiltServerBinary() else {
            throw XCTSkip("fugue-server binary not built yet; build server/ first to run WebSocket integration test")
        }
        let shortID = String(UUID().uuidString.prefix(8))
        let tempDir = URL(fileURLWithPath: "/tmp/fg-ws-\(shortID)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let port = pickEphemeralPort()
        let token = "test-ws-token-\(shortID)"
        let proc = Process()
        proc.executableURL = serverBin
        proc.arguments = [
            "--state-dir", tempDir.path,
            "--http-bind", "127.0.0.1:\(port)",
            "--auth-token", token
        ]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        defer {
            if proc.isRunning { proc.terminate() }
            proc.waitUntilExit()
        }

        // Wait for server socket & HTTP port to become ready
        let sockPath = tempDir.appendingPathComponent("server.sock").path
        let started = runLoop(until: 6.0) { FileManager.default.fileExists(atPath: sockPath) }
        XCTAssertTrue(started, "fugue-server failed to start")
        Thread.sleep(forTimeInterval: 0.15)

        let wsURL = URL(string: "ws://127.0.0.1:\(port)/v1/ws")!

        // 1. Wrong bearer token must fail
        let badClient = FugueServerClient(remoteHostID: UUID(), remoteHostName: "local-ws-bad")
        XCTAssertThrowsError(try badClient.connectWebSocket(wsURL: wsURL, bearerToken: "wrong-token", timeout: 2.0))

        // 2. Valid bearer token connects, creates a session, attaches WorkspaceModel + GHOSTSNP, and streams PTY I/O
        let hostID = UUID()
        let client = FugueServerClient(remoteHostID: hostID, remoteHostName: "local-ws-test")
        try client.connectWebSocket(wsURL: wsURL, bearerToken: token, timeout: 4.0)
        defer { client.disconnect() }
        XCTAssertTrue(client.isConnected)
        XCTAssertEqual(client.remoteHostID, hostID)
        XCTAssertEqual(client.remoteHostName, "local-ws-test")

        let info = try client.fetchServerInfo()
        XCTAssertFalse(info.version.isEmpty)

        let created = try client.createSession(label: "ws-remote-session", cwd: "/tmp", command: ["/bin/sh"], cols: 80, rows: 24)
        XCTAssertEqual(created.label, "ws-remote-session")

        let suite = TestDefaults.name("fugue-ws-model-\(shortID)")
        let defaults = TestDefaults.suite(suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = WorkspaceSessionStore()
        let model = WorkspaceModel(
            cwd: "/tmp",
            defaults: defaults,
            startShell: false,
            sessionStore: store,
            controlID: created.uuid,
            serverClient: client
        )
        model.attachToServerSession(created, client: client)
        XCTAssertTrue(model.isRemoteSession)
        XCTAssertEqual(model.remoteHostID, hostID)
        XCTAssertEqual(model.remoteHostName, "local-ws-test")

        let pane = try XCTUnwrap(model.focusedPane)
        XCTAssertTrue(pane.isServerBacked)

        pane.send(Data("echo WS_REMOTE_OK_9421\n".utf8))
        let sawLive = runLoop(until: 5.0) {
            pane.capture().contains("WS_REMOTE_OK_9421")
        }
        XCTAssertTrue(sawLive, "Expected live output over WebSocket; got: \(pane.capture())")

        // 3. Detach and reconnect with a second WebSocket client — session & scrollback persist!
        model.detachAll()
        client.disconnect()

        let client2 = FugueServerClient(remoteHostID: hostID, remoteHostName: "local-ws-test")
        try client2.connectWebSocket(wsURL: wsURL, bearerToken: token, timeout: 4.0)
        defer { client2.disconnect() }
        let state = try client2.fetchState()
        let restored = try XCTUnwrap(state.sessions.first(where: { $0.session_id == created.session_id }))

        let store2 = WorkspaceSessionStore()
        let model2 = WorkspaceModel(
            cwd: "/tmp",
            defaults: defaults,
            startShell: false,
            sessionStore: store2,
            controlID: restored.uuid,
            serverClient: client2
        )
        model2.attachToServerSession(restored, client: client2)
        defer { model2.detachAll() }
        let pane2 = try XCTUnwrap(model2.focusedPane)
        let sawSnapshot = runLoop(until: 5.0) {
            pane2.capture().contains("WS_REMOTE_OK_9421")
        }
        XCTAssertTrue(sawSnapshot, "Expected GHOSTSNP snapshot replay over WebSocket; got: \(pane2.capture())")
    }

    func testServerPanePreservesSeenStatusAcrossSameStateUpdatesAndReconnect() throws {
        let blockUUID = UUID()
        let blockID = "block:\(blockUUID.uuidString)"
        let windowID = "window:\(UUID().uuidString)"
        let sessionID = "session:\(UUID().uuidString)"
        defer { TerminalPane.clearRememberedSeenStatusKeys(for: blockUUID) }

        let client = FugueServerClient(remoteHostID: UUID(), remoteHostName: "win-box")
        let doneT1 = ServerProgramStatusDTO(
            id: "agent",
            state: 2,
            kind: 0,
            progress: -1,
            app: "claude",
            message: "Done",
            title: "Done",
            updated_at_ms: 1_700_000_001_000
        )
        let block = ServerBlockSnapshotDTO(
            block_id: blockID,
            window_id: windowID,
            session_id: sessionID,
            title: "claude",
            label: nil,
            program_name: "claude",
            cwd: "/tmp",
            cols: 80,
            rows: 24,
            cell_width: 9,
            cell_height: 20,
            pid: 100,
            foreground_group: 100,
            starting: false,
            exited: nil,
            output_seq: 0,
            statuses: ["agent": doneT1]
        )

        let pane1 = try TerminalPane(serverClient: client, block: block, preferGeneratedTitles: true)
        XCTAssertEqual(pane1.unseenStatus?.state, 2)

        // User views the remote tab -> blue dot disappears
        pane1.markStatusesSeen()
        XCTAssertNil(pane1.unseenStatus)

        // Even if an older server sends the same (id, state) with a newer timestamp, unseenStatus stays nil
        var doneT2 = doneT1
        doneT2.updated_at_ms = 1_700_000_050_000
        pane1.applyServerStatuses(["agent": doneT2])
        XCTAssertNil(pane1.unseenStatus)

        // Reconnect after detach() -> recreated pane remembers the already-seen status
        pane1.detach()
        let pane2 = try TerminalPane(serverClient: client, block: block, preferGeneratedTitles: true)
        XCTAssertNil(pane2.unseenStatus)

        // Genuine new transition: Done (2) -> Working (1) -> Done (2) at a new timestamp DOES show a new dot
        var working = doneT1
        working.state = 1
        working.message = "Working"
        working.updated_at_ms = 1_700_000_060_000
        pane2.applyServerStatuses(["agent": working])
        XCTAssertNil(pane2.unseenStatus)

        var doneNew = doneT1
        doneNew.updated_at_ms = 1_700_000_090_000
        pane2.applyServerStatuses(["agent": doneNew])
        XCTAssertEqual(pane2.unseenStatus?.state, 2)

        // Explicit close clears remembered seen keys for that block
        pane2.close()
        XCTAssertTrue(TerminalPane.rememberedSeenStatusKeys(for: blockUUID).isEmpty)
    }

    func testParseOSC7WorkingDirectoryUnixAndWindows() {
        XCTAssertEqual(
            TerminalPane.parseOSC7WorkingDirectory("file://devbox.local/data00/home/dev/my%20repo"),
            "/data00/home/dev/my repo"
        )
        XCTAssertEqual(
            TerminalPane.parseOSC7WorkingDirectory("file://localhost/C:/Users/dev/my%20repo"),
            "C:/Users/dev/my repo"
        )
        XCTAssertEqual(
            TerminalPane.parseOSC7WorkingDirectory("file:///D:/Work/project"),
            "D:/Work/project"
        )
        XCTAssertEqual(
            TerminalPane.parseOSC7WorkingDirectory("/var/tmp"),
            "/var/tmp"
        )
    }

    func testRemotePathAbbreviationUnixAndWindows() {
        let linuxHomes = ["/home/dev", "/data00/home/dev"]
        XCTAssertEqual(LocalPathCatalog.abbreviated("/data00/home/dev", remoteHomes: linuxHomes), "~")
        XCTAssertEqual(LocalPathCatalog.abbreviated("/data00/home/dev/repos/Fugue", remoteHomes: linuxHomes), "~/repos/Fugue")
        XCTAssertEqual(LocalPathCatalog.abbreviated("/home/dev/work", remoteHomes: linuxHomes), "~/work")
        XCTAssertEqual(LocalPathCatalog.abbreviated("/data00/home/dev2/other", remoteHomes: linuxHomes), "/data00/home/dev2/other")

        let winHomes = [#"C:\Users\Developer"#]
        XCTAssertEqual(LocalPathCatalog.abbreviated(#"C:\Users\Developer"#, remoteHomes: winHomes), "~")
        XCTAssertEqual(LocalPathCatalog.abbreviated("C:/Users/Developer/repos/App", remoteHomes: winHomes), "~/repos/App")
        XCTAssertEqual(LocalPathCatalog.abbreviated(#"c:\users\developer\Desktop"#, remoteHomes: winHomes), #"~\Desktop"#)
        XCTAssertEqual(LocalPathCatalog.abbreviated(#"D:\Data"#, remoteHomes: winHomes), #"D:\Data"#)
    }

    func testServerPaneUpdatesDirectoryTitleAndProgramInRealTime() throws {
        let blockUUID = UUID()
        let blockID = "block:\(blockUUID.uuidString)"
        let windowID = "window:\(UUID().uuidString)"
        let sessionID = "session:\(UUID().uuidString)"

        let client = FugueServerClient(remoteHostID: UUID(), remoteHostName: "devbox")
        client.setRemoteHomeDirectoriesForTesting(["/home/dev", "/data00/home/dev"])

        // Older remote server starts with bash having set a shell prompt OSC title
        let initialBlock = ServerBlockSnapshotDTO(
            block_id: blockID,
            window_id: windowID,
            session_id: sessionID,
            title: "dev@devbox: /data00/home/dev",
            label: nil,
            program_name: "bash",
            cwd: "/data00/home/dev",
            cols: 80,
            rows: 24,
            cell_width: 9,
            cell_height: 20,
            pid: 100,
            foreground_group: 100,
            starting: false,
            exited: nil,
            output_seq: 0,
            statuses: [:]
        )

        let pane = try TerminalPane(serverClient: client, block: initialBlock, preferGeneratedTitles: true)
        defer { pane.detach() }

        XCTAssertEqual(pane.title, "bash")
        XCTAssertEqual(pane.displayPath, "~")
        XCTAssertFalse(pane.titleIsReported)

        // 1. Live VT OSC 7 + OSC 0 from remote shell immediately update cwd (and keep shell title generated)
        pane.receiveServerOutput(Data("\u{1B}]7;file://devbox/data00/home/dev/repos/Fugue\u{07}\u{1B}]0;dev@devbox: ~/repos/Fugue\u{07}".utf8))
        XCTAssertEqual(pane.cwd, "/data00/home/dev/repos/Fugue")
        XCTAssertEqual(pane.displayPath, "~/repos/Fugue")
        XCTAssertEqual(pane.title, "bash")
        XCTAssertEqual(pane.titlePath, "~/repos/Fugue")

        // 2. Program changes to `agy` while an un-upgraded server still carries bash's stale title
        pane.applyServerMeta(ServerBlockMetaDTO(
            block_id: blockID,
            title: "dev@devbox: /data00/home/dev",
            label: nil,
            program_name: "agy",
            cwd: "/data00/home/dev/repos/Fugue",
            pid: 100,
            foreground_group: 200,
            exited: nil,
            statuses: [:]
        ))
        XCTAssertEqual(pane.programName, "agy")
        XCTAssertEqual(pane.title, ProgramIconCatalog.displayName(for: "agy"))
        XCTAssertEqual(pane.titlePath, "~/repos/Fugue")

        // 3. Program switches to `claude` and reports a session title via OSC 0
        pane.applyServerMeta(ServerBlockMetaDTO(
            block_id: blockID,
            title: "✶ Fix remote sync",
            label: nil,
            program_name: "claude",
            cwd: "/data00/home/dev/repos/Fugue",
            pid: 100,
            foreground_group: 300,
            exited: nil,
            statuses: [:]
        ))
        XCTAssertEqual(pane.title, "Fix remote sync")
        XCTAssertTrue(pane.titleIsReported)
        XCTAssertEqual(pane.titlePath, "~/repos/Fugue")

        // 4. Exiting back to `bash` restores "bash" + new directory
        pane.applyServerMeta(ServerBlockMetaDTO(
            block_id: blockID,
            title: "bash",
            label: nil,
            program_name: "bash",
            cwd: "/data00/home/dev/other",
            pid: 100,
            foreground_group: 100,
            exited: nil,
            statuses: [:]
        ))
        XCTAssertEqual(pane.programName, "bash")
        XCTAssertEqual(pane.title, "bash")
        XCTAssertFalse(pane.titleIsReported)
        XCTAssertEqual(pane.displayPath, "~/other")
        XCTAssertEqual(pane.titlePath, "~/other")
    }

    func testLiveLinuxDevboxRemoteConnectIfEnabled() throws {
        guard ProcessInfo.processInfo.environment["FUGUE_LIVE_DEVBOX_TEST"] == "1" else {
            throw XCTSkip("Set FUGUE_LIVE_DEVBOX_TEST=1 to run live Linux devbox WebSocket + SSH tests")
        }
        let host = ProcessInfo.processInfo.environment["FUGUE_DEVBOX_HOST"] ?? "192.0.2.22"
        let user = ProcessInfo.processInfo.environment["FUGUE_DEVBOX_USER"] ?? "devbox.qa"
        let token = ProcessInfo.processInfo.environment["FUGUE_DEVBOX_TOKEN"] ?? ""
        let wsURL = try XCTUnwrap(URL(string: "ws://\(host):17777/v1/ws"))

        // 1. Live WebSocket direct connection to Linux devbox
        let wsClient = FugueServerClient(remoteHostID: UUID(), remoteHostName: "devbox-ws")
        try wsClient.connectWebSocket(wsURL: wsURL, bearerToken: token.isEmpty ? nil : token, timeout: 6.0)
        defer { wsClient.disconnect() }
        let wsInfo = try wsClient.fetchServerInfo()
        XCTAssertFalse(wsInfo.version.isEmpty)
        let wsState = try wsClient.fetchState()
        XCTAssertGreaterThanOrEqual(wsState.sessions.count, 1)

        // 2. Live SSH tunnel connection to Linux devbox
        let sshClient = FugueServerClient(remoteHostID: UUID(), remoteHostName: "devbox-ssh")
        try sshClient.connectSSH(sshTarget: "\(user)@\(host)", port: nil, timeout: 12.0)
        defer { sshClient.disconnect() }
        let sshInfo = try sshClient.fetchServerInfo()
        XCTAssertEqual(sshInfo.version, wsInfo.version)
        let sshState = try sshClient.fetchState()
        XCTAssertEqual(sshState.sessions.map(\.session_id), wsState.sessions.map(\.session_id))
    }

    /// A staged copy of this checkout's build (never one inside the checkout, `dist/` included).
    private func findBuiltServerBinary() -> URL? {
        TestServerBinary.firstBuilt([.release, .debug])
    }

    private func pickEphemeralPort() -> UInt16 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return 18777 }
        defer { Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard ok == 0 else { return 18777 }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        return UInt16(bigEndian: addr.sin_port)
    }
}
