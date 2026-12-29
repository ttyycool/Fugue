import AppKit
import Foundation
import FugueConfigurationValue
import FugueControlProtocol
import XCTest
@testable import Fugue
import FugueTestDefaults

/// `session.create`: a session made for a client (Fugue Agents) while another app is frontmost, so
/// Fugue has no key window; `fugue do session.new` depends on one.
final class LocalControlSessionCreateTests: XCTestCase {
    @MainActor
    private final class FakeHosts: LocalControlRemoteHosts {
        var controlHostStates: [(record: RemoteHostRecord, state: RemoteHostConnectionState)] = []
        var made: [(host: UUID, label: String?, cwd: String?, select: Bool)] = []
        var reconnectedForSession: [UUID] = []
        /// What the host answers.
        var answer: Result<UUID, Error> = .success(UUID())
        func createSessionOrReconnect(on hostID: UUID, label: String?, cwd: String?) {
            reconnectedForSession.append(hostID)
        }
        func createSession(
            on hostID: UUID, label: String?, cwd: String?, select: Bool,
            completion: (@MainActor (Result<UUID, Error>) -> Void)?
        ) -> Bool {
            guard controlHostStates.first(where: { $0.record.id == hostID })?.state.isConnected == true else { return false }
            made.append((hostID, label, cwd, select))
            let answer = self.answer
            // The host answers later, over its connection.
            DispatchQueue.main.async { MainActor.assumeIsolated { completion?(answer) } }
            return true
        }
    }

    private struct HostRefused: Error, LocalizedError {
        var errorDescription: String? { "no room" }
    }

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
    }

    private func defaults() throws -> UserDefaults {
        let suite = TestDefaults.name("fugue-session-create-\(UUID().uuidString)")
        let value = try XCTUnwrap(TestDefaults.suite(suite))
        addTeardownBlock { value.removePersistentDomain(forName: suite) }
        return value
    }

    private func info() -> ServerInfoDTO {
        ServerInfoDTO(protocolVersion: 1, server_pid: 7, version: "0.9.1", uptime_seconds: 1, state_dir: "/tmp",
                      session_count: 0, window_count: 0, block_count: 0,
                      feishu_enabled: false, feishu_state: "off", feishu_bindings: 0)
    }

    @MainActor
    func testCreatesALocalSessionWithNoKeyWindowAndReturnsIt() throws {
        let defaults = try defaults()
        let first = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let window = WorkspaceWindow(model: first)
        defer { window.close() }
        let delegate = AppDelegate()
        delegate.windows = [window]
        // Fugue Agents is frontmost: Fugue has no key or main window.
        delegate.windowContext = { AppWindowContext(key: nil, main: nil, modal: nil) }
        let router = LocalControlRouter(delegate)

        let made = try XCTUnwrap(try router.call("session.create", ["label": "deck-build", "cwd": "/tmp", "select": false]) as? [String: Any])
        let sessionID = try XCTUnwrap(made["session_id"] as? String)
        XCTAssertEqual(made["label"] as? String, "deck-build")
        XCTAssertNil(made["host_id"])
        let created = try XCTUnwrap(delegate.allLiveModels.first { "session:" + $0.controlID.uuidString == sessionID })
        XCTAssertTrue(created !== first)
        XCTAssertTrue(created.sessionStore === first.sessionStore, "joins the open window's sessions")
        XCTAssertEqual(created.workspaceName, "deck-build")
        XCTAssertTrue(window.model === first, "select: false leaves the window on its session")
        XCTAssertFalse(window.isKeyWindow || window.isMainWindow, "Fugue is not brought forward over the client")
        XCTAssertEqual(delegate.windows.count, 1, "no new window")

        // Listed under the same id (`list` lists windows; these test sessions start no shell).
        let listed = try XCTUnwrap((try router.call("session.list", [:]) as? [String: Any])?["sessions"] as? [[String: Any]])
        XCTAssertTrue(listed.contains { $0["session_id"] as? String == sessionID })

        // Selected by default, as New Session does.
        let shown = try XCTUnwrap(try router.call("session.create", [:]) as? [String: Any])
        XCTAssertEqual("session:" + window.model.controlID.uuidString, shown["session_id"] as? String)

        XCTAssertThrowsError(try router.call("session.create", ["cwd": "relative/dir"])) {
            XCTAssertEqual(($0 as? LocalControlFailure)?.code, .badRequest)
        }
        XCTAssertThrowsError(try router.call("session.create", ["cwd": "/no/such/dir-\(UUID().uuidString)"])) {
            XCTAssertEqual(($0 as? LocalControlFailure)?.code, .badRequest)
        }
        XCTAssertThrowsError(try router.call("session.create", ["label": 7])) {
            XCTAssertEqual(($0 as? LocalControlFailure)?.code, .badRequest)
        }
        XCTAssertNotNil(LocalControlAPICatalog.method(named: "session.create"))
    }

    /// A window showing a remote host's session would make the new session on that host: the new
    /// one joins a window's session on this Mac instead.
    @MainActor
    func testALocalSessionIsNeverMadeBesideOnlyARemoteHostsSession() throws {
        let defaults = try defaults()
        let remoteLooking = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        remoteLooking.remoteHostID = UUID()
        let local = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let remoteWindow = WorkspaceWindow(model: remoteLooking)
        let localWindow = WorkspaceWindow(model: local)
        defer { [remoteWindow, localWindow].forEach { $0.close() } }
        let delegate = AppDelegate()
        delegate.windows = [remoteWindow, localWindow]
        delegate.windowContext = { AppWindowContext(key: remoteWindow, main: remoteWindow, modal: nil) }
        let router = LocalControlRouter(delegate)

        let made = try XCTUnwrap(try router.call("session.create", ["select": false]) as? [String: Any])
        let created = try XCTUnwrap(delegate.allLiveModels.first { "session:" + $0.controlID.uuidString == made["session_id"] as? String })
        XCTAssertTrue(created.sessionStore === local.sessionStore)
        XCTAssertNil(created.remoteHostID)
    }

    @MainActor
    func testWithNoWindowANewWindowHoldsTheSession() throws {
        let delegate = AppDelegate()
        delegate.windowContext = { AppWindowContext(key: nil, main: nil, modal: nil) }
        let router = LocalControlRouter(delegate)
        let made = try XCTUnwrap(try router.call("session.create", ["label": "fresh", "cwd": "/tmp", "select": false]) as? [String: Any])
        defer { delegate.windows.forEach { $0.close() } }
        XCTAssertEqual(delegate.windows.count, 1)
        XCTAssertEqual(made["session_id"] as? String, "session:" + (delegate.windows.first?.model.controlID.uuidString ?? "-"))
        XCTAssertEqual(made["label"] as? String, "fresh")
        // Opened behind, not made key: the client (Deck) keeps the focus.
        XCTAssertFalse(delegate.windows.first?.isKeyWindow ?? true)
        XCTAssertFalse(delegate.windows.first?.isMainWindow ?? true)
    }

    private func runLoop(until timeout: TimeInterval, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    /// Sessions on this Mac run in its fugue-server. A session made beside one (`session.create`,
    /// and New Session itself) opens with a shell window on that server: before, it was made with
    /// no window at all, so `list` never showed it and Deck reported that nothing was made.
    @MainActor
    func testASessionMadeBesideAServerSessionOpensWithAWindowOnTheServer() throws {
        guard let serverBin = TestServerBinary.firstBuilt()?.path else {
            throw XCTSkip("fugue-server binary not built yet")
        }
        let stateDir = URL(fileURLWithPath: "/tmp/fg-sc-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: stateDir) }
        let socket = stateDir.appendingPathComponent("server.sock").path
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: serverBin)
        proc.arguments = ["--state-dir", stateDir.path, "--socket", socket,
                          "--control-socket", stateDir.appendingPathComponent("control.sock").path, "--http-bind", "127.0.0.1:0"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        defer { if proc.isRunning { proc.terminate(); proc.waitUntilExit() } }
        let client = FugueServerClient(stateDirectory: stateDir)
        XCTAssertTrue(runLoop(until: 5) { client.connectUnixSocket(path: socket) })
        defer { client.disconnect() }

        let dto = try client.createSession(label: "anchor", cwd: "/tmp", command: ["/bin/sh"])
        let anchor = WorkspaceModel(cwd: "/tmp", defaults: try defaults(), startShell: false, sessionStore: WorkspaceSessionStore(),
                                    controlID: dto.uuid, serverClient: client)
        anchor.attachToServerSession(dto, client: client)
        let window = WorkspaceWindow(model: anchor)
        defer { window.close() }
        let delegate = AppDelegate()
        delegate.windows = [window]
        delegate.windowContext = { AppWindowContext(key: nil, main: nil, modal: nil) }
        let router = LocalControlRouter(delegate)

        let made = try XCTUnwrap(try router.call("session.create", ["label": "on-server", "cwd": "/tmp", "select": false]) as? [String: Any])
        let windows = try XCTUnwrap(made["windows"] as? [[String: Any]])
        XCTAssertEqual(windows.count, 1, "\(made)")
        let created = try XCTUnwrap(delegate.allLiveModels.first { "session:" + $0.controlID.uuidString == made["session_id"] as? String })
        XCTAssertTrue(created.serverClient === client, "made on this Mac's server")
        let listed = try XCTUnwrap(try router.handle(LocalControlRequest(op: "list"))["sessions"] as? [[String: Any]])
        XCTAssertTrue(listed.contains { $0["session_id"] as? String == made["session_id"] as? String })
        XCTAssertTrue(runLoop(until: 5) { (try? client.fetchState())?.sessions.contains { $0.uuid == created.controlID } == true })

        // New Session (`fugue do session.new`, the menu) beside it as well.
        let beside = anchor.createSession(select: false)
        XCTAssertFalse(beside.tabs.isEmpty, "New Session beside a server session opens a window")
    }

    @MainActor
    func testOnARemoteHostTheSocketAnswersWithTheSessionTheHostMade() throws {
        let devbox = RemoteHostRecord(id: UUID(), label: "DevBox", address: "ssh://dev@10.0.0.2", kind: .ssh, token: nil)
        let old = RemoteHostRecord(id: UUID(), label: "Old", address: "ssh://me@old", kind: .ssh, token: nil)
        let fake = FakeHosts()
        fake.controlHostStates = [(devbox, .connected(info())), (old, .disconnected(nil))]
        let madeID = UUID()
        fake.answer = .success(madeID)
        let delegate = AppDelegate()
        let router = LocalControlRouter(delegate)
        router.remoteHosts = fake

        // In process nothing waits: accepted, made without bringing Fugue forward.
        let accepted = try XCTUnwrap(try router.call("session.create", ["host_id": devbox.id.uuidString, "label": "build", "select": false]) as? [String: Any])
        XCTAssertEqual(accepted["accepted"] as? Bool, true)
        XCTAssertEqual(accepted["state"] as? String, "connected")
        XCTAssertEqual(fake.made.count, 1)
        XCTAssertEqual(fake.made.first?.label, "build")
        XCTAssertEqual(fake.made.first?.select, false)

        // An offline host is reconnected first and makes its session once up.
        let offline = try XCTUnwrap(try router.call("session.create", ["host_id": "host:" + old.id.uuidString]) as? [String: Any])
        XCTAssertEqual(offline["accepted"] as? Bool, true)
        XCTAssertEqual(fake.reconnectedForSession, [old.id])
        XCTAssertThrowsError(try router.call("session.create", ["host_id": UUID().uuidString])) {
            XCTAssertEqual(($0 as? LocalControlFailure)?.code, .notFound)
        }

        // Over the socket the reply waits for the host's session.
        let directory = URL(fileURLWithPath: "/tmp/fugue-session-create-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("app.sock").path
        let server = try LocalControlServer(path: path, delegate: delegate)
        defer { server.stop() }
        server.router.remoteHosts = fake
        func exchange(_ args: [String: ConfigurationValue]) -> Result<[String: Any], Error> {
            var reply: Result<[String: Any], Error> = .failure(HostRefused())
            let done = expectation(description: "socket reply")
            let request = LocalControlRequest(op: "call", args: args, method: "session.create")
            DispatchQueue.global().async {
                reply = Result { try LocalControlSocket.exchange(request, path: path) }
                done.fulfill()
            }
            wait(for: [done], timeout: 10)
            return reply
        }
        let made = try exchange(["host_id": .string(devbox.id.uuidString), "select": .bool(false)]).get()
        let result = try XCTUnwrap(made["result"] as? [String: Any])
        XCTAssertEqual(result["session_id"] as? String, "session:" + madeID.uuidString)
        XCTAssertEqual(result["host_id"] as? String, devbox.id.uuidString)

        fake.answer = .failure(HostRefused())
        guard case .failure(let error) = exchange(["host_id": .string(devbox.id.uuidString)]) else {
            return XCTFail("the host's refusal is an error")
        }
        XCTAssertTrue((error as? LocalControlFailure)?.message.contains("no room") == true, "\(error)")
        withExtendedLifetime(delegate) {}
    }
}
