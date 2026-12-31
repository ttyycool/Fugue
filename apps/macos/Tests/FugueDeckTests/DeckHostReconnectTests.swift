import Darwin
import Foundation
import FugueRPCWire
import XCTest
@testable import FugueDeck
import FugueTestDefaults

/// Deck keeps a remote host connected (`DeckStore+HostReconnect.swift`): a host that drops or
/// never answered is tried again for as long as it is listed, a connection that went silent is
/// noticed by the heartbeat, and a nudge (wake, network change, Deck coming forward) retries at
/// once. Scratch `fugue-server` processes (`server/target/debug`) on scratch folders and ports
/// stand in for the host; timings run at 1/20 of their length.
@MainActor
final class DeckHostReconnectTests: XCTestCase {
    private var procs: [Process] = []
    private var dirs: [String] = []
    private var stores: [DeckStore] = []

    override func setUp() async throws {
        try await super.setUp()
        FugueReconnectPolicy.timeScale = 0.05
    }

    override func tearDown() async throws {
        for store in stores {
            store.hostHeartbeat?.cancel()
            for id in store.hosts.map(\.id) {
                store.forgetHostRetry(id: id)
                store.dropClient(hostID: id)
            }
        }
        for p in procs where p.isRunning {
            kill(p.processIdentifier, SIGCONT)
            p.terminate()
            p.waitUntilExit()
        }
        for dir in dirs { try? FileManager.default.removeItem(atPath: dir) }
        FugueReconnectPolicy.timeScale = 1
        try await super.tearDown()
    }

    func testAKilledHostComesBackByItselfAfterItsBackoffGrew() async throws {
        let (port, token) = (freePort(), "tok-\(UUID().uuidString.prefix(6))")
        let dir = try await startServer(port: port, token: token, dir: nil, label: "Far")
        let store = makeStore()
        let id = await store.attachTestRemoteHost(name: "far", url: "http://127.0.0.1:\(port)", token: token)
        XCTAssertTrue(host(store, id)?.isConnected == true, "\(String(describing: host(store, id)?.errorMessage))")

        signalServers(SIGKILL)
        try await waitUntil("dropped", 10) { self.host(store, id)?.isConnected == false }
        // Past five tries the waits are capped (3 s here, a minute for real), and tries go on.
        try await waitUntil("capped", 15) { (store.hostRetryAttempt(id: id) ?? 0) >= 7 }
        XCTAssertNotNil(host(store, id)?.errorMessage)

        _ = try await startServer(port: port, token: token, dir: dir, label: "Back")
        try await waitUntil("back", 20) { self.host(store, id)?.isConnected == true }
        XCTAssertNil(store.hostRetryAttempt(id: id))
        try await waitUntil("its sessions", 10) { self.host(store, id)?.allSessions.contains { $0.label == "Back" } == true }
    }

    func testAStoppedHostIsNoticedByTheHeartbeatAndRejoinedOnceItContinues() async throws {
        let (port, token) = (freePort(), "tok-\(UUID().uuidString.prefix(6))")
        _ = try await startServer(port: port, token: token, dir: nil, label: "Frozen")
        let store = makeStore()
        store.startHostHeartbeat()
        let id = await store.attachTestRemoteHost(name: "frozen", url: "http://127.0.0.1:\(port)", token: token)
        XCTAssertTrue(host(store, id)?.isConnected == true)

        signalServers(SIGSTOP)
        let stoppedAt = Date()
        try await waitUntil("noticed", 10) { self.host(store, id)?.isConnected == false }
        XCTAssertLessThan(Date().timeIntervalSince(stoppedAt), 5, "a silent host is noticed by the ping")

        signalServers(SIGCONT)
        try await waitUntil("rejoined", 30) { self.host(store, id)?.isConnected == true }
    }

    func testANudgeRetriesAHostThatNeverAnsweredAtOnce() async throws {
        let (port, token) = (freePort(), "tok-\(UUID().uuidString.prefix(6))")
        let store = makeStore()
        let id = await store.attachTestRemoteHost(name: "late", url: "http://127.0.0.1:\(port)", token: token)
        XCTAssertTrue(host(store, id)?.isConnected == false)
        XCTAssertNotNil(host(store, id)?.errorMessage, "a first failure shows why")
        // Waits capped at 3 s (2.4 to 3.6 s with jitter).
        try await waitUntil("capped", 15) { (store.hostRetryAttempt(id: id) ?? 0) >= 7 }
        _ = try await startServer(port: port, token: token, dir: nil, label: "Late")
        // A nudge never comes closer than 0.25 s here (5 s for real) to the last try.
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertNotNil(store.hostRetryAttempt(id: id), "still waiting")
        store.nudgeHosts()
        let nudgedAt = Date()
        try await waitUntil("nudged", 10) { self.host(store, id)?.isConnected == true }
        XCTAssertLessThan(Date().timeIntervalSince(nudgedAt), 2.0)
    }

    func testARemovedHostStopsRetrying() async throws {
        let store = makeStore()
        let id = await store.attachTestRemoteHost(name: "gone", url: "http://127.0.0.1:\(freePort())", token: "t")
        XCTAssertNotNil(store.hostRetryAttempt(id: id))
        await store.applyRemoteHosts([])
        XCTAssertNil(store.hostRetryAttempt(id: id))
        XCTAssertFalse(store.hosts.contains { $0.id == id })
    }

    // MARK: - Helpers

    private func makeStore() -> DeckStore {
        let empty = "/tmp/fg-dhr-\(UUID().uuidString.prefix(6))"
        try? FileManager.default.createDirectory(atPath: empty, withIntermediateDirectories: true)
        dirs.append(empty)
        let store = DeckStore(autoStart: false, localControlDirectory: empty)
        stores.append(store)
        return store
    }

    private func host(_ store: DeckStore, _ id: String) -> DeckHostRuntime? {
        store.hosts.first { $0.id == id }
    }

    /// A scratch `fugue-server` on `port` with a session called `label`; `dir` starts it again on
    /// an earlier folder. Returns its folder.
    private func startServer(port: Int, token: String, dir: String?, label: String) async throws -> String {
        let bin = TestServerBinary.url(.debug).path
        guard FileManager.default.isExecutableFile(atPath: bin) else {
            throw XCTSkip("build server/ first (cargo build --bin fugue-server)")
        }
        let folder = dir ?? "/tmp/fg-dhr-\(UUID().uuidString.prefix(6))"
        if dir == nil {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            dirs.append(folder)
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = ["--state-dir", folder, "--http-bind", "127.0.0.1:\(port)", "--auth-token", token, "--relay", "none"]
        proc.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("FUGUE_") && !$0.key.lowercased().hasSuffix("_proxy") }
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        procs.append(proc)
        let setup = DeckServerClient(host: DeckHostConfig(id: "setup", name: "setup", isLocal: false, url: "http://127.0.0.1:\(port)", token: token))
        var up = false
        for _ in 0..<100 {
            if (try? await setup.connect()) != nil { up = true; break }
            setup.disconnect()
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertTrue(up, "the scratch server never listened")
        _ = try await setup.rpcRaw(method: "session.create", params: ["label": label, "cwd": "/tmp", "command": ["/bin/cat"]])
        setup.disconnect()
        return folder
    }

    private func signalServers(_ sig: Int32) {
        for p in procs where p.isRunning {
            kill(p.processIdentifier, sig)
            if sig == SIGKILL { p.waitUntilExit() }
        }
    }

    private func waitUntil(_ what: String, _ timeout: TimeInterval, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                XCTFail("timed out: \(what)")
                return
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private func freePort() -> Int {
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
        return Int(UInt16(bigEndian: addr.sin_port))
    }
}
