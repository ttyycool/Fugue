import Darwin
import Foundation
import XCTest
@testable import Fugue
@testable import FugueControlProtocol
import FugueTestDefaults

/// `RemoteHostManager` with this Mac's server keeping the host list (`remote_hosts.v1`): the
/// first attach hands the server the hosts saved in the app's defaults, the list then follows
/// the server (changes another client makes included), and the manager's own edits go to it.
/// Runs a scratch `fugue-server` (`server/target/debug`) in its own state directory.
@MainActor
final class RemoteHostRegistryTests: XCTestCase {
    private var proc: Process?
    private var stateDir: URL!
    private var suites: [String] = []

    override func tearDown() async throws {
        if let proc, proc.isRunning {
            proc.terminate()
            proc.waitUntilExit()
        }
        if let stateDir { try? FileManager.default.removeItem(at: stateDir) }
        for suite in suites { UserDefaults().removePersistentDomain(forName: suite) }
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

    /// A scratch server and a client connected to its socket.
    private func startServer() throws -> (FugueServerClient, String) {
        guard let bin = serverBinary() else {
            throw XCTSkip("fugue-server is not built (cargo build -p fugue-server)")
        }
        stateDir = URL(fileURLWithPath: "/tmp/fg-rhr-\(UUID().uuidString.prefix(8))", isDirectory: true)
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
        return (client, sock)
    }

    /// A link in a remote host's terminal: the host's own pages open at an address of this Mac, which
    /// the server answers through the host; public ones, and those of this Mac's terminals, as they are.
    func testARemoteTerminalsLocalLinksOpenThroughItsHost() throws {
        let (client, _) = try startServer()
        defer { client.disconnect() }
        let hostID = UUID()
        _ = try client.remoteHostsAdd(RemoteHostRecord(id: hostID, label: "box", address: "http://127.0.0.1:9", kind: .http, token: "tok"))
        func opened(_ address: String, hostID: UUID?) throws -> URL {
            var got: [URL] = []
            XCTAssertTrue(RemoteHostLinks.open(try XCTUnwrap(URL(string: address)), hostID: hostID, server: client) { got.append($0); return true })
            XCTAssertTrue(runLoop(until: 4) { !got.isEmpty }, "nothing opened for \(address)")
            return try XCTUnwrap(got.first)
        }
        let lan = try opened("http://192.168.7.20:8080/a?b=1#c", hostID: hostID)
        XCTAssertEqual(lan.host, "127.0.0.1")
        XCTAssertNotNil(lan.port)
        XCTAssertTrue(lan.absoluteString.hasSuffix("/a?b=1#c"), lan.absoluteString)
        let page = try opened("http://localhost:5173/", hostID: hostID)
        XCTAssertTrue(["localhost", "127.0.0.1"].contains(page.host), page.absoluteString)
        for (address, host) in [("https://example.com/docs", hostID as UUID?), ("http://192.168.7.20:8080/", nil),
                                ("mailto:a@b.com", hostID), ("http://localhost:5173/", UUID())] {
            XCTAssertEqual(try opened(address, hostID: host).absoluteString, address)
        }
    }

    private func defaults(with records: [RemoteHostRecord]) throws -> UserDefaults {
        let suite = TestDefaults.name("fugue-rh-registry-\(UUID().uuidString.prefix(8))")
        suites.append(suite)
        let d = TestDefaults.suite(suite)!
        d.set(try JSONEncoder().encode(records), forKey: "remoteHosts")
        return d
    }

    func testTheServerKeepsTheListAndTheManagerFollowsIt() throws {
        let (client, _) = try startServer()
        defer { client.disconnect() }
        let idA = UUID(), idB = UUID()
        let saved = [
            RemoteHostRecord(id: idA, label: "Win", address: "http://192.0.2.22:8765/t/win-5f4e3d2c1b0a", kind: .http, token: "tok-a"),
            RemoteHostRecord(id: idB, label: "Linux", address: "ssh://dev@192.0.2.22", kind: .ssh, token: nil),
        ]
        let defaults = try defaults(with: saved)
        let manager = RemoteHostManager(defaults: defaults)
        XCTAssertEqual(manager.hosts.map(\.id), [idA, idB])

        // First attach: the server takes the app's hosts, ids and tokens included.
        XCTAssertEqual(attach(manager, client), true)
        XCTAssertTrue(manager.registry === client)
        let listed = try client.remoteHostsList().hosts
        XCTAssertEqual(listed.map(\.id), [idA.uuidString, idB.uuidString])
        XCTAssertEqual(listed.first?.token, "tok-a", "the local socket is given tokens")
        XCTAssertEqual(manager.hosts, saved)

        // Another client (Deck, the CLI) adds, renames and removes hosts: the manager follows.
        let other = FugueServerClient(stateDirectory: stateDir)
        XCTAssertTrue(other.tryConnect())
        defer { other.disconnect() }
        let added = try other.remoteHostsAdd(RemoteHostRecord(id: UUID(), label: "Devbox", address: "http://127.0.0.1:1", kind: .http, token: "tok-d"))
        XCTAssertTrue(runLoop(until: 5) { manager.hosts.count == 3 })
        XCTAssertEqual(manager.hosts.last?.label, "Devbox")
        XCTAssertEqual(manager.hosts.last?.token, "tok-d")
        // The hosts of the first list wait for the launch (which tests skip); a host added later
        // is connected at once (nobody listens on port 1, so it ends disconnected with a reason).
        XCTAssertEqual(manager.state(for: idA), .disconnected(nil))
        XCTAssertNotEqual(manager.state(for: try XCTUnwrap(UUID(uuidString: added.id))), .disconnected(nil))

        var updated: RemoteHostRecord?
        manager.onRemoteHostUpdated = { updated = $0 }
        var renamed = saved[0]
        renamed.label = "Windows Office PC"
        _ = try other.remoteHostsUpdate(renamed)
        XCTAssertTrue(runLoop(until: 5) { manager.host(withID: idA)?.label == "Windows Office PC" })
        XCTAssertEqual(updated?.id, idA)

        var removedID: UUID?
        manager.onRemoteHostDisconnected = { removedID = $0 }
        try other.remoteHostsRemove(id: idB)
        XCTAssertTrue(runLoop(until: 5) { manager.host(withID: idB) == nil })
        XCTAssertEqual(removedID, idB)

        // The manager's own rename and removal go to the server.
        var renameResult: Result<RemoteHostRecord, Error>?
        manager.updateHost(hostID: idA, rawAddress: saved[0].address, token: "tok-a", label: "Win 2") { renameResult = $0 }
        XCTAssertTrue(runLoop(until: 5) { renameResult != nil })
        XCTAssertEqual(try renameResult?.get().label, "Win 2")
        XCTAssertEqual(try client.remoteHostsList().hosts.first { $0.id == idA.uuidString }?.name, "Win 2")

        manager.remove(hostID: idA)
        XCTAssertTrue(runLoop(until: 5) { (try? client.remoteHostsList().hosts.contains { $0.id == idA.uuidString }) == false })

        // The defaults keep a copy of the server's list (for a launch without the server). The
        // copy follows the server's `remote_hosts.changed` event, which can arrive after the
        // server already lists the removal: wait for it.
        func cachedLabels() -> [String] {
            ((try? JSONDecoder().decode([RemoteHostRecord].self, from: defaults.data(forKey: "remoteHosts") ?? Data())) ?? []).map(\.label)
        }
        XCTAssertTrue(runLoop(until: 5) { cachedLabels() == ["Devbox"] }, "cache: \(cachedLabels())")
        let cached = try JSONDecoder().decode([RemoteHostRecord].self, from: XCTUnwrap(defaults.data(forKey: "remoteHosts")))
        XCTAssertEqual(cached.map(\.label), ["Devbox"])

        // The app's hosts are taken once: another manager's own list does not come back.
        let later = RemoteHostManager(defaults: try self.defaults(with: [
            RemoteHostRecord(id: UUID(), label: "Stale", address: "http://stale:1", kind: .http, token: nil),
        ]))
        XCTAssertEqual(attach(later, client), true)
        XCTAssertEqual(later.hosts.map(\.label), ["Devbox"])
    }

    func testAddingAHostConnectsThenSavesItOnTheServer() throws {
        let (client, sock) = try startServer()
        defer { client.disconnect() }
        let manager = RemoteHostManager(defaults: try defaults(with: []))
        XCTAssertEqual(attach(manager, client), true)

        // The scratch server itself, by its socket, stands in for a remote host.
        var result: Result<RemoteHostRecord, Error>?
        manager.addAndConnect(rawAddress: sock, token: nil, label: "Scratch") { result = $0 }
        XCTAssertTrue(runLoop(until: 10) { result != nil })
        let record = try XCTUnwrap(result).get()
        defer { manager.disconnect(hostID: record.id) }
        XCTAssertTrue(manager.state(for: record.id).isConnected)
        let listed = try client.remoteHostsList().hosts
        XCTAssertEqual(listed.map(\.id), [record.id.uuidString])
        XCTAssertEqual(listed.first?.kind, "unixSocket")
        XCTAssertEqual(listed.first?.name, "Scratch")
        XCTAssertEqual(manager.hosts.map(\.id), [record.id])

        // An address the add dialog refuses never reaches the server.
        var refused: Result<RemoteHostRecord, Error>?
        manager.addAndConnect(rawAddress: "not an address", token: nil, label: nil) { refused = $0 }
        guard case .failure = try XCTUnwrap(refused) else { return XCTFail("an invalid address was accepted") }
        XCTAssertEqual(try client.remoteHostsList().hosts.count, 1)
    }

    /// The Web Shell's server connects every host in its list at once; the Terminal used to list a
    /// host another client added and connect it only on Reconnect when its launch had not connected
    /// the saved hosts (`--debug-socket`, `--cwd`). A host the user disconnected stays so.
    func testAHostAnotherClientAddsIsConnectedAtOnce() throws {
        let (client, sock) = try startServer()
        defer { client.disconnect() }
        let manager = RemoteHostManager(defaults: try defaults(with: []))
        XCTAssertEqual(attach(manager, client), true)

        // Another client (a Web Shell page, Deck, the CLI) saves the scratch server, by its socket.
        let other = FugueServerClient(stateDirectory: stateDir)
        XCTAssertTrue(other.tryConnect())
        defer { other.disconnect() }
        guard case .success(let parsed) = ParsedRemoteHostAddress.parse(sock) else { return XCTFail("the socket path does not parse") }
        let added = try other.remoteHostsAdd(RemoteHostRecord(id: UUID(), label: "Elsewhere", address: parsed.normalizedAddress, kind: parsed.kind, token: nil))
        let id = try XCTUnwrap(UUID(uuidString: added.id))
        XCTAssertTrue(runLoop(until: 10) { manager.state(for: id).isConnected }, "never connected: \(manager.state(for: id))")
        XCTAssertNotNil(manager.client(for: id))

        // Disconnected by the user: another client's rename keeps it disconnected.
        manager.disconnect(hostID: id)
        var renamed = try XCTUnwrap(manager.host(withID: id))
        renamed.label = "Elsewhere 2"
        _ = try other.remoteHostsUpdate(renamed)
        XCTAssertTrue(runLoop(until: 5) { manager.host(withID: id)?.label == "Elsewhere 2" })
        _ = runLoop(until: 0.5) { false }
        XCTAssertEqual(manager.state(for: id), .disconnected(nil))
        XCTAssertNil(manager.client(for: id))
    }

    func testWithoutAServerThatKeepsTheListTheDefaultsAreTheList() throws {
        let id = UUID()
        let defaults = try defaults(with: [RemoteHostRecord(id: id, label: "Box", address: "http://box:1", kind: .http, token: nil)])
        let manager = RemoteHostManager(defaults: defaults)
        XCTAssertEqual(attach(manager, nil), false)
        XCTAssertNil(manager.registry)
        manager.remove(hostID: id)
        XCTAssertTrue(manager.hosts.isEmpty)
        XCTAssertEqual(RemoteHostManager(defaults: defaults).hosts, [])
    }
}

private extension RemoteHostRegistryTests {
    func attach(_ manager: RemoteHostManager, _ client: FugueServerClient?) -> Bool? {
        var attached: Bool?
        manager.attachRegistry(client) { attached = $0 }
        _ = runLoop(until: 5) { attached != nil }
        return attached
    }
}
