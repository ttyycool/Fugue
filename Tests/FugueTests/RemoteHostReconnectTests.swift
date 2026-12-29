import Darwin
import Foundation
import XCTest
@testable import Fugue
import FugueRPCWire
import FugueTestDefaults

/// `RemoteHostManager` keeps a remote host connected: a host that drops or never answered is
/// tried again for as long as it is saved (the backoff caps, it never gives up), a connection that
/// went silent is noticed by the heartbeat, and a nudge (wake, network change, Fugue coming
/// forward) retries at once. Scratch `fugue-server` processes (`server/target/debug`) on scratch
/// folders and ports stand in for the host; timings run at 1/20 of their length.
@MainActor
final class RemoteHostReconnectTests: XCTestCase {
    private var procs: [Process] = []
    private var dirs: [URL] = []
    private var suites: [String] = []
    private var managers: [RemoteHostManager] = []

    override func setUp() async throws {
        try await super.setUp()
        FugueReconnectPolicy.timeScale = 0.05
    }

    override func tearDown() async throws {
        for manager in managers { manager.disconnectAllForShutdown() }
        for p in procs where p.isRunning {
            kill(p.processIdentifier, SIGCONT)
            p.terminate()
            p.waitUntilExit()
        }
        for dir in dirs { try? FileManager.default.removeItem(at: dir) }
        for suite in suites { UserDefaults().removePersistentDomain(forName: suite) }
        FugueReconnectPolicy.timeScale = 1
        try await super.tearDown()
    }

    func testRetryWaitsGrowToAMinuteWithJitterAndNeverStop() {
        FugueReconnectPolicy.timeScale = 1
        XCTAssertEqual((1...9).map { FugueReconnectPolicy.delay(attempt: $0) }, [2, 4, 8, 16, 30, 60, 60, 60, 60])
        XCTAssertEqual(FugueReconnectPolicy.delay(attempt: 10_000), 60)
        XCTAssertEqual(FugueReconnectPolicy.jitteredDelay(attempt: 6, random: 0), 48, accuracy: 0.001)
        XCTAssertEqual(FugueReconnectPolicy.jitteredDelay(attempt: 6, random: 1), 72, accuracy: 0.001)
        let waits = (0..<200).map { _ in FugueReconnectPolicy.jitteredDelay(attempt: 6) }
        XCTAssertTrue(waits.allSatisfy { (48...72).contains($0) })
        XCTAssertGreaterThan(Set(waits).count, 50, "waits are spread")
    }

    func testAKilledHostComesBackByItselfAfterItsBackoffGrew() throws {
        let (manager, port, token) = try managerWithServer(label: "Far")
        let id = try addHost(manager, port: port, token: token)

        killServers(SIGKILL)
        XCTAssertTrue(runLoop(until: 10) { if case .reconnecting = manager.state(for: id) { return true }; return false },
                      "\(manager.state(for: id))")
        XCTAssertTrue(runLoop(until: 15) { manager.state(for: id) == .disconnected(L("Connection refused")) },
                      "\(manager.state(for: id))")
        // Past five tries the waits are capped (3 s here, a minute for real), and tries go on.
        XCTAssertTrue(runLoop(until: 15) { (manager.retryAttempt(for: id) ?? 0) >= 7 }, "\(String(describing: manager.retryAttempt(for: id)))")

        try startServer(port: port, token: token, reuse: true, label: "Back")
        XCTAssertTrue(runLoop(until: 20) { manager.state(for: id).isConnected }, "\(manager.state(for: id))")
        XCTAssertNil(manager.retryAttempt(for: id))
    }

    func testAHostThatNeverAnsweredIsReachedOnceItListens() throws {
        let manager = makeManager()
        let port = pickPort()
        let token = "late-\(UUID().uuidString.prefix(8))"
        let id = UUID()
        manager.applyRegistryList([ServerRemoteHostDTO(id: id.uuidString, name: "late", address: "http://127.0.0.1:\(port)", kind: "http", token: token)])
        manager.reconnect(hostID: id)
        XCTAssertTrue(runLoop(until: 10) { manager.retryAttempt(for: id) != nil }, "\(manager.state(for: id))")
        guard case .disconnected(let reason) = manager.state(for: id) else {
            return XCTFail("a first failure shows why: \(manager.state(for: id))")
        }
        XCTAssertNotNil(reason)
        Thread.sleep(forTimeInterval: 0.2)
        try startServer(port: port, token: token, reuse: false, label: "Late")
        XCTAssertTrue(runLoop(until: 20) { manager.state(for: id).isConnected }, "\(manager.state(for: id))")
    }

    func testAStoppedHostIsNoticedByTheHeartbeatAndRejoinedOnceItContinues() throws {
        let (manager, port, token) = try managerWithServer(label: "Frozen")
        let id = try addHost(manager, port: port, token: token)
        _ = port
        _ = token

        killServers(SIGSTOP)
        let stoppedAt = Date()
        XCTAssertTrue(runLoop(until: 10) { !manager.state(for: id).isConnected }, "\(manager.state(for: id))")
        XCTAssertLessThan(Date().timeIntervalSince(stoppedAt), 5, "a silent host is noticed by the ping")
        _ = runLoop(until: 2) { false }
        XCTAssertFalse(manager.state(for: id).isConnected)

        killServers(SIGCONT)
        XCTAssertTrue(runLoop(until: 30) { manager.state(for: id).isConnected }, "\(manager.state(for: id))")
    }

    func testANudgeRetriesAWaitingHostAtOnce() throws {
        let manager = makeManager()
        let port = pickPort()
        let token = "nudge-\(UUID().uuidString.prefix(8))"
        let id = UUID()
        manager.applyRegistryList([ServerRemoteHostDTO(id: id.uuidString, name: "nudged", address: "http://127.0.0.1:\(port)", kind: "http", token: token)])
        manager.reconnect(hostID: id)
        // Waits capped at 3 s (2.4 to 3.6 s with jitter).
        XCTAssertTrue(runLoop(until: 15) { (manager.retryAttempt(for: id) ?? 0) >= 7 })
        try startServer(port: port, token: token, reuse: false, label: "Nudged")
        // A nudge never comes closer than 0.25 s here (5 s for real) to the last try.
        _ = runLoop(until: 0.4) { false }
        guard let waiting = manager.retryAttempt(for: id) else { return XCTFail("tried meanwhile") }
        manager.nudge()
        XCTAssertNil(manager.retryAttempt(for: id), "the nudge tries now (it was waiting on try \(waiting))")
        let nudgedAt = Date()
        XCTAssertTrue(runLoop(until: 10) { manager.state(for: id).isConnected }, "\(manager.state(for: id))")
        XCTAssertLessThan(Date().timeIntervalSince(nudgedAt), 2.0)
    }

    func testADisconnectedByHandHostIsNotRetried() throws {
        let (manager, port, token) = try managerWithServer(label: "Kept")
        let id = try addHost(manager, port: port, token: token)
        manager.disconnect(hostID: id)
        XCTAssertNil(manager.retryAttempt(for: id))
        _ = runLoop(until: 2) { false }
        XCTAssertEqual(manager.state(for: id), .disconnected(nil))
        XCTAssertNil(manager.retryAttempt(for: id))
    }

    func testAHostBehindARelayComesBackWhenItsTunnelDoes() throws {
        let relayDir = URL(fileURLWithPath: "/tmp/fg-rcr-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: relayDir, withIntermediateDirectories: true)
        dirs.append(relayDir)
        let relayPort = pickPort()
        let relayToken = "relay-\(UUID().uuidString.prefix(8))"
        let relayURL = "http://127.0.0.1:\(relayPort)"
        var relay = try startRelay(port: relayPort, token: relayToken, state: relayDir)
        let (port, token) = (pickPort(), "win-\(UUID().uuidString.prefix(8))")
        let tunnel = "win-\(UUID().uuidString.prefix(8).lowercased())"
        try startServer(port: port, token: token, reuse: false, label: "Win", relay: [relayURL, relayToken, tunnel])
        XCTAssertTrue(runLoop(until: 20) { Self.tunnelUp(relayPort: relayPort, tunnel: tunnel) }, "the tunnel never came up")
        let manager = makeManager()
        var added: Result<RemoteHostRecord, Error>?
        manager.addAndConnect(rawAddress: "\(relayURL)/t/\(tunnel)", token: token, label: "win") { added = $0 }
        XCTAssertTrue(runLoop(until: 15) { added != nil })
        let id = try XCTUnwrap(added).get().id
        XCTAssertTrue(manager.state(for: id).isConnected)

        // The relay restarts: the tunnel drops, the Win server registers again with the same id,
        // and the host is connected again with no Reconnect.
        relay.terminate()
        relay.waitUntilExit()
        XCTAssertTrue(runLoop(until: 10) { !manager.state(for: id).isConnected }, "\(manager.state(for: id))")
        _ = runLoop(until: 3) { false }
        relay = try startRelay(port: relayPort, token: relayToken, state: relayDir)
        XCTAssertTrue(runLoop(until: 40) { Self.tunnelUp(relayPort: relayPort, tunnel: tunnel) }, "the tunnel never came back")
        XCTAssertTrue(runLoop(until: 30) { manager.state(for: id).isConnected }, "\(manager.state(for: id))")
        relay.terminate()
        relay.waitUntilExit()
    }

    // MARK: - Helpers

    private func startRelay(port: UInt16, token: String, state: URL) throws -> Process {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        guard let python = ["/usr/bin/python3", "/opt/homebrew/bin/python3", "/usr/local/bin/python3"]
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw XCTSkip("no python3")
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: python)
        p.arguments = ["-I", repoRoot.appendingPathComponent("relay/fugue_relay.py").path,
                       "--host", "127.0.0.1", "--port", "\(port)", "--auth-token", token,
                       "--state-file", state.appendingPathComponent("relay-state.json").path, "--log-level", "warning"]
        p.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("FUGUE_") && !$0.key.lowercased().hasSuffix("_proxy") }
        p.currentDirectoryURL = URL(fileURLWithPath: "/")
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        procs.append(p)
        XCTAssertTrue(runLoop(until: 10) { Self.acceptsTCP(port: port) }, "the scratch relay never listened")
        return p
    }

    /// Whether the relay serves `tunnel` (its server registered).
    private static func tunnelUp(relayPort: UInt16, tunnel: String) -> Bool {
        let url = URL(string: "http://127.0.0.1:\(relayPort)/t/\(tunnel)/healthz")!
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 1
        let done = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable { var ok = false }
        let box = Box()
        let session = URLSession(configuration: config)
        session.dataTask(with: url) { _, response, _ in
            box.ok = (response as? HTTPURLResponse)?.statusCode == 200
            done.signal()
        }.resume()
        _ = done.wait(timeout: .now() + 2)
        session.invalidateAndCancel()
        return box.ok
    }

    private func makeManager() -> RemoteHostManager {
        let suite = TestDefaults.name("fugue-reconnect-\(UUID().uuidString.prefix(8))")
        suites.append(suite)
        let manager = RemoteHostManager(defaults: TestDefaults.suite(suite)!)
        managers.append(manager)
        return manager
    }

    private func managerWithServer(label: String) throws -> (RemoteHostManager, UInt16, String) {
        let port = pickPort()
        let token = "tok-\(UUID().uuidString.prefix(8))"
        try startServer(port: port, token: token, reuse: false, label: label)
        return (makeManager(), port, token)
    }

    private func addHost(_ manager: RemoteHostManager, port: UInt16, token: String) throws -> UUID {
        var added: Result<RemoteHostRecord, Error>?
        manager.addAndConnect(rawAddress: "http://127.0.0.1:\(port)", token: token, label: "far") { added = $0 }
        XCTAssertTrue(runLoop(until: 15) { added != nil })
        let record = try XCTUnwrap(added).get()
        XCTAssertTrue(manager.state(for: record.id).isConnected)
        return record.id
    }

    private var serverDir: URL?

    /// A scratch `fugue-server` on `port` with `token` and a session called `label`; `reuse`
    /// starts it again on the last folder.
    private func startServer(port: UInt16, token: String, reuse: Bool, label: String, relay: [String]? = nil) throws {
        let bin = TestServerBinary.url(.debug)
        guard FileManager.default.isExecutableFile(atPath: bin.path) else {
            throw XCTSkip("fugue-server is not built (cargo build -p fugue-server)")
        }
        let dir: URL
        if reuse, let last = serverDir {
            dir = last
        } else {
            dir = URL(fileURLWithPath: "/tmp/fg-rcn-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            dirs.append(dir)
            serverDir = dir
        }
        let p = Process()
        p.executableURL = bin
        p.arguments = ["--state-dir", dir.path, "--http-bind", "127.0.0.1:\(port)", "--auth-token", token]
            + (relay.map { ["--relay", $0[0], "--relay-auth-token", $0[1], "--tunnel-id", $0[2]] } ?? ["--relay", "none"])
        p.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("FUGUE_") && !$0.key.lowercased().hasSuffix("_proxy") }
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        procs.append(p)
        let sock = dir.appendingPathComponent("server.sock").path
        let client = FugueServerClient(remoteHostID: UUID(), remoteHostName: "setup")
        XCTAssertTrue(runLoop(until: 15) { client.connectUnixSocket(path: sock) }, "the scratch server never listened")
        _ = try client.createSession(label: label, cwd: "/tmp", command: ["/bin/cat"], cols: 80, rows: 24)
        client.disconnect()
        // Its HTTP listener may come up after its socket.
        XCTAssertTrue(runLoop(until: 15) { Self.acceptsTCP(port: port) }, "the scratch server's HTTP port never listened")
    }

    private static func acceptsTCP(port: UInt16) -> Bool {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        defer { Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        } == 0
    }

    private func killServers(_ sig: Int32) {
        for p in procs where p.isRunning {
            kill(p.processIdentifier, sig)
            if sig == SIGKILL { p.waitUntilExit() }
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

    private func pickPort() -> UInt16 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        defer { Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        _ = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.getsockname(fd, $0, &len) }
        }
        return UInt16(bigEndian: addr.sin_port)
    }
}
