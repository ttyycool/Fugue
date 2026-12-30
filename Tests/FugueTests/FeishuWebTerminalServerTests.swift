import AppKit
import CryptoKit
import CTerminal
import Darwin
import JavaScriptCore
import SwiftUI
import XCTest
@testable import Fugue
import FugueTestDefaults

final class FeishuWebTerminalServerTests: XCTestCase {
    private final class AtomicBox<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: Value
        init(_ initial: Value) { self.storage = initial }
        var value: Value {
            get { lock.lock(); defer { lock.unlock() }; return storage }
            set { lock.lock(); storage = newValue; lock.unlock() }
        }
    }

    private static func connect(_ port: UInt16) -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        inet_pton(AF_INET, "127.0.0.1", &address.sin_addr)
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        return fd
    }

    private static func statusLine(of fd: Int32) -> String {
        var buffer = [UInt8](repeating: 0, count: 64)
        let count = read(fd, &buffer, buffer.count)
        guard count > 0 else { return "closed (\(count))" }
        return String(decoding: buffer.prefix(count), as: UTF8.self).components(separatedBy: "\r\n").first ?? ""
    }

    private static func openWebSocket(port: UInt16, path: String) -> (fd: Int32, trailing: Data)? {
        let fd = connect(port)
        guard fd >= 0 else { return nil }
        let wsKey = Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
        let req = [
            "GET \(path) HTTP/1.1",
            "Host: 127.0.0.1:\(port)",
            "Upgrade: websocket",
            "Connection: Upgrade",
            "Sec-WebSocket-Key: \(wsKey)",
            "Sec-WebSocket-Version: 13",
            "",
            ""
        ].joined(separator: "\r\n")
        _ = req.withCString { Darwin.write(fd, $0, strlen($0)) }

        var buffer = Data()
        var scratch = [UInt8](repeating: 0, count: 4096)
        let sep = Data("\r\n\r\n".utf8)
        while buffer.range(of: sep) == nil {
            let n = Darwin.read(fd, &scratch, scratch.count)
            if n <= 0 {
                Darwin.close(fd)
                return nil
            }
            buffer.append(contentsOf: scratch.prefix(n))
        }
        guard let range = buffer.range(of: sep) else {
            Darwin.close(fd)
            return nil
        }
        let head = String(decoding: buffer[..<range.upperBound], as: UTF8.self)
        guard head.contains("101 Switching Protocols") else {
            Darwin.close(fd)
            return nil
        }
        return (fd, Data(buffer[range.upperBound...]))
    }

    private static func sendMaskedWSFrame(fd: Int32, opcode: UInt8, payload: Data = Data()) {
        var frame = Data([0x80 | (opcode & 0x0F)])
        if payload.count < 126 {
            frame.append(0x80 | UInt8(payload.count))
        } else {
            frame.append(0x80 | 126)
            var be = UInt16(payload.count).bigEndian
            withUnsafeBytes(of: &be) { frame.append(contentsOf: $0) }
        }
        let mask: [UInt8] = [0x11, 0x22, 0x33, 0x44]
        frame.append(contentsOf: mask)
        for (i, b) in payload.enumerated() {
            frame.append(b ^ mask[i & 3])
        }
        frame.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                _ = Darwin.write(fd, base, raw.count)
            }
        }
    }

    private static func readNextWSFrame(fd: Int32, buffer: inout Data) -> (opcode: UInt8, payload: Data)? {
        var scratch = [UInt8](repeating: 0, count: 4096)
        func ensure(_ count: Int) -> Bool {
            while buffer.count < count {
                let n = Darwin.read(fd, &scratch, scratch.count)
                if n <= 0 { return false }
                buffer.append(contentsOf: scratch.prefix(n))
            }
            return true
        }
        guard ensure(2) else { return nil }
        let op = buffer[buffer.startIndex] & 0x0F
        var len = Int(buffer[buffer.startIndex + 1] & 0x7F)
        var offset = 2
        if len == 126 {
            guard ensure(4) else { return nil }
            len = (Int(buffer[buffer.startIndex + 2]) << 8) | Int(buffer[buffer.startIndex + 3])
            offset = 4
        } else if len == 127 {
            guard ensure(10) else { return nil }
            var len64: UInt64 = 0
            for i in 0..<8 {
                len64 = (len64 << 8) | UInt64(buffer[buffer.startIndex + 2 + i])
            }
            len = Int(len64)
            offset = 10
        }
        guard ensure(offset + len) else { return nil }
        let payload = Data(buffer[(buffer.startIndex + offset)..<(buffer.startIndex + offset + len)])
        buffer = Data(buffer.dropFirst(offset + len))
        return (op, payload)
    }

    func testListeningSocketIsNotInheritedBySpawnedProcesses() throws {
        let server = FeishuWebTerminalServer { _ in nil }
        try server.start(bindAddress: "127.0.0.1")
        defer { server.stop() }
        var listeners: [Int32] = []
        for fd in Int32(0)..<Int32(4096) where fcntl(fd, F_GETFD) >= 0 {
            var address = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let named = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
            }
            if named == 0, address.sin_family == sa_family_t(AF_INET), UInt16(bigEndian: address.sin_port) == server.port {
                listeners.append(fd)
            }
        }
        XCTAssertEqual(listeners.count, 1)
        for fd in listeners {
            XCTAssertNotEqual(fcntl(fd, F_GETFD) & FD_CLOEXEC, 0)
        }
    }

    func testStopWakesAcceptLoopImmediatelyViaSelfPipe() throws {
        let server = FeishuWebTerminalServer { _ in nil }
        try server.start(bindAddress: "127.0.0.1")
        // Give acceptLoop time to block inside poll(..., -1)
        usleep(40_000)
        let started = ProcessInfo.processInfo.systemUptime
        server.stop()
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        XCTAssertLessThan(elapsed, 0.12, "stop() should wake acceptLoop via self-pipe in <100ms, took \(elapsed)s")
        XCTAssertFalse(server.isRunning)
    }

    func testBusyServerAnswersWithAnErrorPageInsteadOfClosing() throws {
        let server = FeishuWebTerminalServer { _ in nil }
        try server.start(bindAddress: "127.0.0.1")
        defer { server.stop() }
        // Each silent client holds a slot until the server's 10 s request timeout.
        let idle = (0..<24).map { _ in Self.connect(server.port) }
        defer { idle.forEach { close($0) } }
        usleep(300_000)
        let refused = Self.connect(server.port)
        defer { close(refused) }
        XCTAssertEqual(Self.statusLine(of: refused), "HTTP/1.1 503 Service Unavailable")
    }

    @MainActor
    func testWebSocketLivenessTimeoutClosesSilentClientAndKeepsPongingClient() throws {
        _ = NSApplication.shared
        let originalShell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        let suite = TestDefaults.name("FugueWTLiveness-" + UUID().uuidString)
        let defaults = TestDefaults.suite(suite)!
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        defer {
            model.closeAll()
            if let originalShell { setenv("SHELL", originalShell, 1) } else { unsetenv("SHELL") }
            defaults.removeTestSuite(named: suite)
        }

        let paneID = model.tabs[0].focused
        let server = FeishuWebTerminalServer { [weak model] id in
            guard let model, !model.isClosed, let pane = model.panes[id], !pane.isClosed else { return nil }
            return (pane: pane, title: "Liveness")
        }
        server.webSocketPingInterval = 0.08
        server.webSocketLivenessTimeout = 0.25
        try server.start(bindAddress: "127.0.0.1")
        defer { server.stop() }

        let link = try XCTUnwrap(server.issueLink(paneID: paneID, writable: true))
        let parsed = try XCTUnwrap(URLComponents(string: link.url))
        let wsPath = parsed.path + "/?" + (parsed.percentEncodedQuery ?? "")
        let serverPort = server.port

        // Connect both clients off main actor (handshake hops onto @MainActor)
        let connected = DispatchSemaphore(value: 0)
        let silentPairBox = AtomicBox<(fd: Int32, trailing: Data)?>(nil)
        let pongPairBox = AtomicBox<(fd: Int32, trailing: Data)?>(nil)
        DispatchQueue.global().async {
            silentPairBox.value = Self.openWebSocket(port: serverPort, path: wsPath)
            pongPairBox.value = Self.openWebSocket(port: serverPort, path: wsPath)
            connected.signal()
        }
        while connected.wait(timeout: .now()) == .timedOut {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        let silent = try XCTUnwrap(silentPairBox.value)
        let pong = try XCTUnwrap(pongPairBox.value)
        defer {
            Darwin.close(silent.fd)
            Darwin.close(pong.fd)
        }
        XCTAssertTrue(pollUntil(timeout: 2.0) { server.activeConnectionCount == 2 })

        // Background reader for ponging client: replies to server Pings (0x9) with masked Pong (0xA)
        let pongDone = DispatchSemaphore(value: 0)
        let pongClosedEarlyBox = AtomicBox<Bool>(false)
        let stopPong = AtomicBox<Bool>(false)
        defer { stopPong.value = true }
        DispatchQueue.global().async {
            var buf = pong.trailing
            var tv = timeval(tv_sec: 1, tv_usec: 0)
            setsockopt(pong.fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            let keepAliveUntil = Date().addingTimeInterval(0.75)
            while Date() < keepAliveUntil && !stopPong.value {
                guard let (op, payload) = Self.readNextWSFrame(fd: pong.fd, buffer: &buf) else {
                    pongClosedEarlyBox.value = true
                    break
                }
                if op == 0x9 {
                    Self.sendMaskedWSFrame(fd: pong.fd, opcode: 0xA, payload: payload)
                }
            }
            pongDone.signal()
        }

        // Silent client must be reaped by liveness timeout while ponging client stays connected
        XCTAssertTrue(
            pollUntil(timeout: 2.0) { server.activeConnectionCount == 1 },
            "Expected silent half-open client to be closed; active=\(server.activeConnectionCount)"
        )

        while pongDone.wait(timeout: .now()) == .timedOut {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertFalse(pongClosedEarlyBox.value, "Ponging client should stay alive across ping cycles")
        XCTAssertEqual(server.activeConnectionCount, 1)
    }

    @MainActor
    func testClosingUnboundPaneClosesActiveWebSocketAndEvictsMobileInputMode() throws {
        _ = NSApplication.shared
        let originalShell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        let suite = TestDefaults.name("FugueWTPaneClose-" + UUID().uuidString)
        let defaults = TestDefaults.suite(suite)!
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        defer {
            model.closeAll()
            if let originalShell { setenv("SHELL", originalShell, 1) } else { unsetenv("SHELL") }
            defaults.removeTestSuite(named: suite)
        }

        let paneID = model.tabs[0].focused
        let pane = try XCTUnwrap(model.panes[paneID])
        let server = FeishuWebTerminalServer { [weak model] id in
            guard let model, !model.isClosed, let found = model.panes[id], !found.isClosed else { return nil }
            return (pane: found, title: "Unbound")
        }
        try server.start(bindAddress: "127.0.0.1")
        defer { server.stop() }

        let link = try XCTUnwrap(server.issueLink(paneID: paneID, writable: true))
        let parsed = try XCTUnwrap(URLComponents(string: link.url))
        let wsPath = parsed.path + "/?" + (parsed.percentEncodedQuery ?? "")
        let serverPort = server.port

        let ready = DispatchSemaphore(value: 0)
        let pairBox = AtomicBox<(fd: Int32, trailing: Data)?>(nil)
        DispatchQueue.global().async {
            pairBox.value = Self.openWebSocket(port: serverPort, path: wsPath)
            ready.signal()
        }
        while ready.wait(timeout: .now()) == .timedOut {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        let client = try XCTUnwrap(pairBox.value)
        defer { Darwin.close(client.fd) }

        // Set mobile_input_mode so mobileInputModeByPane tracks this pane
        Self.sendMaskedWSFrame(fd: client.fd, opcode: 0x1, payload: Data(#"{"type":"mobile_input_mode","mode":"live"}"#.utf8))
        XCTAssertTrue(pollUntil(timeout: 2.0) { server.trackedMobileInputModeCount == 1 })

        // Close the pane directly without calling server.revoke(paneID:) (simulating unbound /nav pane close)
        pane.close()

        XCTAssertTrue(
            pollUntil(timeout: 2.0) { server.activeConnectionCount == 0 && server.trackedMobileInputModeCount == 0 },
            "Closing pane should close WS session (active=\(server.activeConnectionCount)) and evict mobileInputMode (tracked=\(server.trackedMobileInputModeCount))"
        )
    }

    @MainActor
    func testRevokeIsNonBlockingOnMainActorAndDeliversClose1008() throws {
        _ = NSApplication.shared
        let originalShell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        let suite = TestDefaults.name("FugueWTRevoke-" + UUID().uuidString)
        let defaults = TestDefaults.suite(suite)!
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        defer {
            model.closeAll()
            if let originalShell { setenv("SHELL", originalShell, 1) } else { unsetenv("SHELL") }
            defaults.removeTestSuite(named: suite)
        }

        let paneID = model.tabs[0].focused
        let server = FeishuWebTerminalServer { [weak model] id in
            guard let model, !model.isClosed, let found = model.panes[id], !found.isClosed else { return nil }
            return (pane: found, title: "Revoke")
        }
        try server.start(bindAddress: "127.0.0.1")
        defer { server.stop() }

        let link = try XCTUnwrap(server.issueLink(paneID: paneID, writable: true))
        let parsed = try XCTUnwrap(URLComponents(string: link.url))
        let wsPath = parsed.path + "/?" + (parsed.percentEncodedQuery ?? "")
        let serverPort = server.port

        let ready = DispatchSemaphore(value: 0)
        let pairBox = AtomicBox<(fd: Int32, trailing: Data)?>(nil)
        DispatchQueue.global().async {
            pairBox.value = Self.openWebSocket(port: serverPort, path: wsPath)
            ready.signal()
        }
        while ready.wait(timeout: .now()) == .timedOut {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        let client = try XCTUnwrap(pairBox.value)
        defer { Darwin.close(client.fd) }

        let closeCodeBox = AtomicBox<UInt16?>(nil)
        let readDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            var buf = client.trailing
            while let (op, payload) = Self.readNextWSFrame(fd: client.fd, buffer: &buf) {
                if op == 0x8, payload.count >= 2 {
                    closeCodeBox.value = (UInt16(payload[payload.startIndex]) << 8) | UInt16(payload[payload.startIndex + 1])
                    break
                }
            }
            readDone.signal()
        }

        // Wait briefly so initial handshake frames are delivered
        _ = pollUntil(timeout: 1.0) { server.activeConnectionCount == 1 }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        let t0 = ProcessInfo.processInfo.systemUptime
        server.revoke(paneID: paneID)
        let revokeElapsed = ProcessInfo.processInfo.systemUptime - t0
        XCTAssertLessThan(revokeElapsed, 0.05, "revoke must not perform blocking writes on @MainActor")

        while readDone.wait(timeout: .now()) == .timedOut {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(closeCodeBox.value, 1008)
        XCTAssertTrue(pollUntil(timeout: 2.0) { server.activeConnectionCount == 0 })
    }

    /// Ending a pane's Feishu topic (its agent exited) revokes the pane's Feishu links. A browser that
    /// came in through the permanent Web Shell URL and is watching the same pane must stay connected:
    /// the page treats close code 1008 as "link expired" and stops reconnecting.
    @MainActor
    func testRevokingAPaneKeepsPermanentWebShellViewersOfThatPaneConnected() throws {
        _ = NSApplication.shared
        let originalShell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        let suite = TestDefaults.name("FugueWTRevokePermanent-" + UUID().uuidString)
        let defaults = TestDefaults.suite(suite)!
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        defer {
            model.closeAll()
            if let originalShell { setenv("SHELL", originalShell, 1) } else { unsetenv("SHELL") }
            defaults.removeTestSuite(named: suite)
        }

        let paneID = model.tabs[0].focused
        let server = FeishuWebTerminalServer { [weak model] id in
            guard let model, !model.isClosed, let found = model.panes[id], !found.isClosed else { return nil }
            return (pane: found, title: "Revoke")
        }
        try server.start(bindAddress: "127.0.0.1")
        defer { server.stop() }
        server.setPermanentAccessToken("permanent_secret_token_0123456789abcdef")
        let permanentSession = try XCTUnwrap(server.issueOrReusePermanentSessionToken())

        let feishuLink = try XCTUnwrap(server.issueLink(paneID: paneID, writable: true))
        let feishuURL = try XCTUnwrap(URLComponents(string: feishuLink.url))
        let feishuPath = feishuURL.path + "/?" + (feishuURL.percentEncodedQuery ?? "")
        let permanentPath = "/s/\(paneID.uuidString.lowercased())/?token=\(permanentSession)"
        let serverPort = server.port

        func open(_ path: String) throws -> (fd: Int32, trailing: Data) {
            let ready = DispatchSemaphore(value: 0)
            let box = AtomicBox<(fd: Int32, trailing: Data)?>(nil)
            DispatchQueue.global().async {
                box.value = Self.openWebSocket(port: serverPort, path: path)
                ready.signal()
            }
            while ready.wait(timeout: .now()) == .timedOut {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            return try XCTUnwrap(box.value, "WebSocket upgrade failed for \(path)")
        }
        /// Reads frames until a close frame arrives (records its code) or the socket is quiet for 3 s.
        func watchForClose(_ client: (fd: Int32, trailing: Data)) -> (code: AtomicBox<UInt16?>, done: DispatchSemaphore) {
            let code = AtomicBox<UInt16?>(nil)
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                var buf = client.trailing
                while let (op, payload) = Self.readNextWSFrame(fd: client.fd, buffer: &buf) {
                    if op == 0x8, payload.count >= 2 {
                        code.value = (UInt16(payload[payload.startIndex]) << 8) | UInt16(payload[payload.startIndex + 1])
                        break
                    }
                }
                done.signal()
            }
            return (code, done)
        }

        let feishuClient = try open(feishuPath)
        defer { Darwin.close(feishuClient.fd) }
        let permanentClient = try open(permanentPath)
        defer { Darwin.close(permanentClient.fd) }
        XCTAssertTrue(pollUntil(timeout: 2.0) { server.activeConnectionCount == 2 })
        let feishuWatch = watchForClose(feishuClient)
        let permanentWatch = watchForClose(permanentClient)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        server.revoke(paneID: paneID)

        while feishuWatch.done.wait(timeout: .now()) == .timedOut {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(feishuWatch.code.value, 1008, "The Feishu link to the pane ends with its topic")
        while permanentWatch.done.wait(timeout: .now()) == .timedOut {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertNil(permanentWatch.code.value, "The permanent Web Shell viewer must not be closed")
        XCTAssertEqual(server.activeConnectionCount, 1)
        XCTAssertTrue(server.isPermanentWorkspaceToken(permanentSession))
    }

    @MainActor
    func testStopClearsTrackedMobileInputModes() throws {
        _ = NSApplication.shared
        let originalShell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        let suite = TestDefaults.name("FugueWTStopClear-" + UUID().uuidString)
        let defaults = TestDefaults.suite(suite)!
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        defer {
            model.closeAll()
            if let originalShell { setenv("SHELL", originalShell, 1) } else { unsetenv("SHELL") }
            defaults.removeTestSuite(named: suite)
        }

        let paneID = model.tabs[0].focused
        let server = FeishuWebTerminalServer { [weak model] id in
            guard let model, !model.isClosed, let found = model.panes[id], !found.isClosed else { return nil }
            return (pane: found, title: "StopClear")
        }
        try server.start(bindAddress: "127.0.0.1")

        let link = try XCTUnwrap(server.issueLink(paneID: paneID, writable: true))
        let parsed = try XCTUnwrap(URLComponents(string: link.url))
        let wsPath = parsed.path + "/?" + (parsed.percentEncodedQuery ?? "")
        let serverPort = server.port

        let ready = DispatchSemaphore(value: 0)
        let pairBox = AtomicBox<(fd: Int32, trailing: Data)?>(nil)
        DispatchQueue.global().async {
            pairBox.value = Self.openWebSocket(port: serverPort, path: wsPath)
            ready.signal()
        }
        while ready.wait(timeout: .now()) == .timedOut {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        let client = try XCTUnwrap(pairBox.value)
        defer { Darwin.close(client.fd) }

        Self.sendMaskedWSFrame(fd: client.fd, opcode: 0x1, payload: Data(#"{"type":"mobile_input_mode","mode":"live"}"#.utf8))
        XCTAssertTrue(pollUntil(timeout: 2.0) { server.trackedMobileInputModeCount == 1 })

        server.stop()
        XCTAssertEqual(server.trackedMobileInputModeCount, 0)
    }

    @MainActor
    func testRapidMobileInputModeTogglesStayOrderedOnPeer() throws {
        _ = NSApplication.shared
        let originalShell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        let suite = TestDefaults.name("FugueWTModeOrder-" + UUID().uuidString)
        let defaults = TestDefaults.suite(suite)!
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        defer {
            model.closeAll()
            if let originalShell { setenv("SHELL", originalShell, 1) } else { unsetenv("SHELL") }
            defaults.removeTestSuite(named: suite)
        }

        let paneID = model.tabs[0].focused
        let server = FeishuWebTerminalServer { [weak model] id in
            guard let model, !model.isClosed, let found = model.panes[id], !found.isClosed else { return nil }
            return (pane: found, title: "ModeOrder")
        }
        try server.start(bindAddress: "127.0.0.1")
        defer { server.stop() }

        let link = try XCTUnwrap(server.issueLink(paneID: paneID, writable: true))
        let parsed = try XCTUnwrap(URLComponents(string: link.url))
        let wsPath = parsed.path + "/?" + (parsed.percentEncodedQuery ?? "")
        let serverPort = server.port

        let connected = DispatchSemaphore(value: 0)
        let senderBox = AtomicBox<(fd: Int32, trailing: Data)?>(nil)
        let peerBox = AtomicBox<(fd: Int32, trailing: Data)?>(nil)
        DispatchQueue.global().async {
            senderBox.value = Self.openWebSocket(port: serverPort, path: wsPath)
            peerBox.value = Self.openWebSocket(port: serverPort, path: wsPath)
            connected.signal()
        }
        while connected.wait(timeout: .now()) == .timedOut {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        let sender = try XCTUnwrap(senderBox.value)
        let peer = try XCTUnwrap(peerBox.value)
        defer {
            Darwin.close(sender.fd)
            Darwin.close(peer.fd)
        }
        XCTAssertTrue(pollUntil(timeout: 2.0) { server.activeConnectionCount == 2 })

        // Collect mobile_input_mode OSC updates received by peer after initial handshake
        let lastModeBox = AtomicBox<String?>(nil)
        let sawModesCount = AtomicBox<Int>(0)
        let stopPeer = AtomicBox<Bool>(false)
        let peerDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            var buf = peer.trailing
            var tv = timeval(tv_sec: 1, tv_usec: 0)
            setsockopt(peer.fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            let deadline = Date().addingTimeInterval(1.5)
            while Date() < deadline && !stopPeer.value {
                guard let (op, payload) = Self.readNextWSFrame(fd: peer.fd, buffer: &buf) else { break }
                if op == 0x1 {
                    let text = String(decoding: payload, as: UTF8.self)
                    if text == FeishuWebTerminalServer.ControlMessage.mobileInputMode("live").jsonText {
                        lastModeBox.value = "live"
                        sawModesCount.value += 1
                    } else if text == FeishuWebTerminalServer.ControlMessage.mobileInputMode("buffer").jsonText {
                        lastModeBox.value = "buffer"
                        sawModesCount.value += 1
                    }
                }
            }
            peerDone.signal()
        }

        // Wait for initial Frame 2 ("buffer") to arrive on peer before toggling
        XCTAssertTrue(pollUntil(timeout: 1.5) { sawModesCount.value >= 1 })

        // Rapidly toggle live -> buffer -> live -> buffer -> live
        for mode in ["live", "buffer", "live", "buffer", "live"] {
            Self.sendMaskedWSFrame(fd: sender.fd, opcode: 0x1, payload: Data(#"{"type":"mobile_input_mode","mode":"\#(mode)"}"#.utf8))
        }

        XCTAssertTrue(pollUntil(timeout: 1.5) { lastModeBox.value == "live" })
        // Wait briefly to confirm no late out-of-order "buffer" overwrites final "live"
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        stopPeer.value = true
        XCTAssertEqual(lastModeBox.value, "live")
        Darwin.shutdown(peer.fd, SHUT_RDWR)
        while peerDone.wait(timeout: .now()) == .timedOut {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    /// The page pings while idle; a pong (any role, even a read-only link) proves the link is alive.
    @MainActor
    func testPingIsAnsweredWithPong() throws {
        _ = NSApplication.shared
        let originalShell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        let suite = TestDefaults.name("FugueWTPing-" + UUID().uuidString)
        let defaults = TestDefaults.suite(suite)!
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        defer {
            model.closeAll()
            if let originalShell { setenv("SHELL", originalShell, 1) } else { unsetenv("SHELL") }
            defaults.removeTestSuite(named: suite)
        }
        let paneID = model.tabs[0].focused
        let server = FeishuWebTerminalServer { [weak model] id in
            guard let model, !model.isClosed, let found = model.panes[id], !found.isClosed else { return nil }
            return (pane: found, title: "Ping")
        }
        try server.start(bindAddress: "127.0.0.1")
        defer { server.stop() }
        XCTAssertEqual(FeishuWebTerminalServer.ControlMessage.pong.jsonText, #"{"fugue":"wt.control","type":"pong"}"#)

        let link = try XCTUnwrap(server.issueLink(paneID: paneID, writable: false))
        let parsed = try XCTUnwrap(URLComponents(string: link.url))
        let wsPath = parsed.path + "/?" + (parsed.percentEncodedQuery ?? "")
        let serverPort = server.port
        let connected = DispatchSemaphore(value: 0)
        let clientBox = AtomicBox<(fd: Int32, trailing: Data)?>(nil)
        DispatchQueue.global().async {
            clientBox.value = Self.openWebSocket(port: serverPort, path: wsPath)
            connected.signal()
        }
        while connected.wait(timeout: .now()) == .timedOut {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        let client = try XCTUnwrap(clientBox.value)
        defer { Darwin.close(client.fd) }

        let sawPong = AtomicBox<Bool>(false)
        let readerDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            var buf = client.trailing
            var tv = timeval(tv_sec: 1, tv_usec: 0)
            setsockopt(client.fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline && !sawPong.value {
                guard let (op, payload) = Self.readNextWSFrame(fd: client.fd, buffer: &buf) else { break }
                if op == 0x1 && String(decoding: payload, as: UTF8.self) == FeishuWebTerminalServer.ControlMessage.pong.jsonText {
                    sawPong.value = true
                }
            }
            readerDone.signal()
        }
        Self.sendMaskedWSFrame(fd: client.fd, opcode: 0x1, payload: Data(#"{"type":"ping"}"#.utf8))
        XCTAssertTrue(pollUntil(timeout: 3.0) { sawPong.value }, "no pong for a ping")
        Darwin.shutdown(client.fd, SHUT_RDWR)
        while readerDone.wait(timeout: .now()) == .timedOut {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    private func extractUnifiedSessionJS(from html: String) throws -> String {
        let start = try XCTUnwrap(html.range(of: "// ── Unified WebTerminal Session Core"), "Missing unified session header")
        let end = try XCTUnwrap(html.range(of: "window.FugueTerminalSession=FugueTerminalSession;"), "Missing unified session footer")
        // The fetch with a time limit, which the page defines earlier (its other requests use it too).
        let fetchStart = try XCTUnwrap(html.range(of: "function _wbFetch("), "Missing _wbFetch")
        let fetchEnd = try XCTUnwrap(html.range(of: "function _wbT("), "Missing the function after _wbFetch")
        return html[fetchStart.lowerBound..<fetchEnd.lowerBound] + "\n" + html[start.lowerBound..<end.upperBound]
    }

    func testHTMLTemplateMicroOptimizationsAndFixedGridFontSettling() throws {
        let html = FeishuWebTerminalHTMLTemplate.render(title: "PerfTest", hasToken: true)
        XCTAssertTrue(html.contains("clearTimeout(openTimer);"), "ws.onclose should clear openTimer")
        XCTAssertTrue(html.contains("var _graphemeSegmenter="), "Intl.Segmenter should be cached outside graphs()")
        XCTAssertFalse(html.contains("new TextEncoder()"), "byte length should avoid per-frame TextEncoder allocation")
        XCTAssertTrue(html.contains("fixedCellCache"), "fixed grid settle should cache measured cell dimensions")
        XCTAssertFalse(html.contains("1989;"), "Untrusted in-band OSC 1989 parsing must be removed")
        XCTAssertTrue(html.contains("function FugueTerminalSession("), "Primary and split panes must share FugueTerminalSession")
        XCTAssertTrue(
            html.contains("if(this.oscPendC>0&&this.oscPendR>0)this.flushPendingPinResize(false);"),
            "History handler must flush pending pin resize before term.reset()"
        )

        let sessionJS = try extractUnifiedSessionJS(from: html)
        let ctx = try XCTUnwrap(JSContext())
        ctx.exceptionHandler = { _, exc in
            XCTFail("JS exception: \(exc?.toString() ?? "unknown")")
        }
        ctx.evaluateScript("""
            var window = {
              devicePixelRatio: 2,
              innerWidth: 460,
              getComputedStyle: function() { return { paddingLeft: '10px', paddingRight: '15px', paddingTop: '6px', paddingBottom: '6px' }; }
            };
            var document = { visibilityState: 'visible' };
            function _wbLogError() {}
            function TextDecoder() { this.decode = function() { return ''; }; }
            var _availW = 460, _availH = 400;
            var _fontWrites = 0, _fontSize = 13;
            function Terminal(opts) {
              _fontSize = opts.fontSize || 13;
              this.cols = 80;
              this.rows = 24;
              this.element = {};
              this.options = {
                get fontSize() { return _fontSize; },
                set fontSize(v) { _fontWrites++; _fontSize = v; },
                lineHeight: 1,
                letterSpacing: 0
              };
              this._core = {
                _renderService: {
                  get dimensions() {
                    return { css: { cell: { width: Math.ceil(_fontSize * 0.6 * 2) / 2, height: Math.ceil(_fontSize * 1.2 * 2) / 2 } } };
                  }
                }
              };
              this.onData = function() {};
              this.loadAddon = function() {};
            }
        """)
        ctx.evaluateScript(sessionJS)

        // Verify _wbUtf8ByteLength matches exact UTF-8 byte lengths across ASCII, CJK, astral emoji, and lone surrogates.
        XCTAssertEqual(ctx.evaluateScript("FugueTerminalSession.utf8ByteLength('hello')").toInt32(), 5)
        XCTAssertEqual(ctx.evaluateScript("FugueTerminalSession.utf8ByteLength('中文测试')").toInt32(), 12)
        XCTAssertEqual(ctx.evaluateScript("FugueTerminalSession.utf8ByteLength('🚀🎉')").toInt32(), 8)
        XCTAssertEqual(ctx.evaluateScript("FugueTerminalSession.utf8ByteLength('\\uD83D')").toInt32(), 3)

        // Verify applyAutoFontSize / _settleFixedGridFont does not thrash +0.5/-0.5 once settled.
        ctx.evaluateScript("""
            var host = {
              getBoundingClientRect: function() { return { width: _availW, height: _availH }; },
              get clientWidth() { return _availW; },
              get clientHeight() { return _availH; },
              classList: { toggle: function() {} },
              scrollTop: 0, scrollLeft: 0
            };
            var sess = new FugueTerminalSession({ hostEl: host, isPrimary: true, hasToken: true });
            sess.fixedSize = true;
            sess.applyAutoFontSize();
        """)
        let settledFont = ctx.evaluateScript("_fontSize").toDouble()
        XCTAssertEqual(settledFont, 9.0, accuracy: 0.01)

        // Repeated calls with unchanged geometry MUST perform 0 fontSize writes (no +0.5/-0.5 WebGL atlas rebuilds!)
        ctx.evaluateScript("_fontWrites = 0; sess.applyAutoFontSize(); sess.applyAutoFontSize(); sess.applyAutoFontSize();")
        XCTAssertEqual(ctx.evaluateScript("_fontWrites").toInt32(), 0)

        // Small viewport growth still too narrow for 9.5 -> 0 speculative +0.5/-0.5 probes thanks to fixedCellCache!
        ctx.evaluateScript("_availW = 464; _fontWrites = 0; sess.applyAutoFontSize();")
        XCTAssertEqual(ctx.evaluateScript("_fontWrites").toInt32(), 0)
        XCTAssertEqual(ctx.evaluateScript("_fontSize").toDouble(), 9.0, accuracy: 0.01)

        // Growing viewport wide enough for 11.5 steps cleanly to 11.5
        ctx.evaluateScript("_availW = 585; _availH = 500; sess.applyAutoFontSize();")
        XCTAssertEqual(ctx.evaluateScript("_fontSize").toDouble(), 11.5, accuracy: 0.01)
    }

    private static func rawHTTPRequest(port: UInt16, rawRequest: String) -> (statusLine: String, headers: String, body: String) {
        let fd = connect(port)
        guard fd >= 0 else { return ("connect failed", "", "") }
        defer { Darwin.close(fd) }
        _ = rawRequest.withCString { Darwin.write(fd, $0, strlen($0)) }
        var data = Data()
        var scratch = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = Darwin.read(fd, &scratch, scratch.count)
            if n <= 0 { break }
            data.append(contentsOf: scratch.prefix(n))
        }
        let text = String(decoding: data, as: UTF8.self)
        let parts = text.components(separatedBy: "\r\n\r\n")
        let head = parts.first ?? ""
        let statusLine = head.components(separatedBy: "\r\n").first ?? ""
        let body = parts.dropFirst().joined(separator: "\r\n\r\n")
        return (statusLine, head, body)
    }

    @MainActor
    func testClosingPaneDeliversClose4410AndServerStopDeliversClose1001() throws {
        _ = NSApplication.shared
        let originalShell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        let suite = TestDefaults.name("FugueWTCloseCodes-" + UUID().uuidString)
        let defaults = TestDefaults.suite(suite)!
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        model.newTab(cwd: "/tmp", label: "Second")
        defer {
            model.closeAll()
            if let originalShell { setenv("SHELL", originalShell, 1) } else { unsetenv("SHELL") }
            defaults.removeTestSuite(named: suite)
        }

        let pane1ID = model.tabs[0].focused
        let pane2ID = model.tabs[1].focused
        let pane1 = try XCTUnwrap(model.panes[pane1ID])
        let server = FeishuWebTerminalServer { [weak model] id in
            guard let model, !model.isClosed, let found = model.panes[id], !found.isClosed else { return nil }
            return (pane: found, title: "CloseCodes")
        }
        try server.start(bindAddress: "127.0.0.1")
        defer { server.stop() }

        let link1 = try XCTUnwrap(server.issueLink(paneID: pane1ID, writable: true))
        let parsed1 = try XCTUnwrap(URLComponents(string: link1.url))
        let wsPath1 = parsed1.path + "/?" + (parsed1.percentEncodedQuery ?? "")

        let link2 = try XCTUnwrap(server.issueLink(paneID: pane2ID, writable: true))
        let parsed2 = try XCTUnwrap(URLComponents(string: link2.url))
        let wsPath2 = parsed2.path + "/?" + (parsed2.percentEncodedQuery ?? "")
        let serverPort = server.port

        let ready = DispatchSemaphore(value: 0)
        let client1Box = AtomicBox<(fd: Int32, trailing: Data)?>(nil)
        let client2Box = AtomicBox<(fd: Int32, trailing: Data)?>(nil)
        DispatchQueue.global().async {
            client1Box.value = Self.openWebSocket(port: serverPort, path: wsPath1)
            client2Box.value = Self.openWebSocket(port: serverPort, path: wsPath2)
            ready.signal()
        }
        while ready.wait(timeout: .now()) == .timedOut {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        let client1 = try XCTUnwrap(client1Box.value)
        let client2 = try XCTUnwrap(client2Box.value)
        defer {
            Darwin.close(client1.fd)
            Darwin.close(client2.fd)
        }
        XCTAssertTrue(pollUntil(timeout: 2.0) { server.activeConnectionCount == 2 })

        let closeCode1 = AtomicBox<UInt16?>(nil)
        let closeCode2 = AtomicBox<UInt16?>(nil)
        let done1 = DispatchSemaphore(value: 0)
        let done2 = DispatchSemaphore(value: 0)

        DispatchQueue.global().async {
            var buf = client1.trailing
            while let (op, payload) = Self.readNextWSFrame(fd: client1.fd, buffer: &buf) {
                if op == 0x8, payload.count >= 2 {
                    closeCode1.value = (UInt16(payload[payload.startIndex]) << 8) | UInt16(payload[payload.startIndex + 1])
                    break
                }
            }
            done1.signal()
        }
        DispatchQueue.global().async {
            var buf = client2.trailing
            while let (op, payload) = Self.readNextWSFrame(fd: client2.fd, buffer: &buf) {
                if op == 0x8, payload.count >= 2 {
                    closeCode2.value = (UInt16(payload[payload.startIndex]) << 8) | UInt16(payload[payload.startIndex + 1])
                    break
                }
            }
            done2.signal()
        }

        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        pane1.close()
        while done1.wait(timeout: .now()) == .timedOut {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(closeCode1.value, 4410, "Closing a pane while WS is open must send custom close code 4410")
        XCTAssertTrue(pollUntil(timeout: 2.0) { server.activeConnectionCount == 1 })

        server.stop()
        while done2.wait(timeout: .now()) == .timedOut {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(closeCode2.value, 1001, "Server stop() must send 1001 Going Away to active WebSocket clients")
    }

    @MainActor
    func testRejectedWebSocketUpgradesReturnMinimalPlainTextWhileGETKeepsHTMLAndHEADHasEmptyBody() throws {
        _ = NSApplication.shared
        let originalShell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        let suite = TestDefaults.name("FugueWTRejectPlain-" + UUID().uuidString)
        let defaults = TestDefaults.suite(suite)!
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        defer {
            model.closeAll()
            if let originalShell { setenv("SHELL", originalShell, 1) } else { unsetenv("SHELL") }
            defaults.removeTestSuite(named: suite)
        }

        let paneID = model.tabs[0].focused
        let pane = try XCTUnwrap(model.panes[paneID])
        let server = FeishuWebTerminalServer { [weak model] id in
            guard let model, !model.isClosed, let found = model.panes[id], !found.isClosed else { return nil }
            return (pane: found, title: "PlainReject")
        }
        try server.start(bindAddress: "127.0.0.1")
        defer { server.stop() }
        let serverPort = server.port

        let validLink = try XCTUnwrap(server.issueLink(paneID: paneID, writable: true))
        let validParsed = try XCTUnwrap(URLComponents(string: validLink.url))
        let validQuery = validParsed.percentEncodedQuery ?? ""
        let ticketLink = try XCTUnwrap(server.issueOneTimeTicketLink(paneID: paneID, writable: true))
        let ticketParsed = try XCTUnwrap(URLComponents(string: ticketLink.url))
        let ticketQuery = ticketParsed.percentEncodedQuery ?? ""

        func runReq(_ raw: String) -> (statusLine: String, headers: String, body: String) {
            let box = AtomicBox<(String, String, String)?>(nil)
            let sem = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                box.value = Self.rawHTTPRequest(port: serverPort, rawRequest: raw)
                sem.signal()
            }
            while sem.wait(timeout: .now()) == .timedOut {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            return box.value ?? ("", "", "")
        }

        func wsUpgradeReq(path: String) -> String {
            [
                "GET \(path) HTTP/1.1",
                "Host: 127.0.0.1:\(serverPort)",
                "Upgrade: websocket",
                "Connection: Upgrade",
                "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==",
                "Sec-WebSocket-Version: 13",
                "",
                ""
            ].joined(separator: "\r\n")
        }

        // 1. WS upgrade with invalid token -> minimal plain-text 403 (no 8.3 KB favicon HTML)
        let ws403 = runReq(wsUpgradeReq(path: "/s/\(paneID.uuidString.lowercased())/?token=bad"))
        XCTAssertEqual(ws403.statusLine, "HTTP/1.1 403 Forbidden")
        XCTAssertTrue(ws403.headers.contains("Content-Type: text/plain; charset=utf-8"), ws403.headers)
        XCTAssertFalse(ws403.body.contains("<html"))
        XCTAssertLessThan(ws403.body.utf8.count, 64)

        // 2. WS upgrade with one-time ticket -> minimal plain-text 403
        let wsTicket = runReq(wsUpgradeReq(path: "/s/\(paneID.uuidString.lowercased())/?\(ticketQuery)"))
        XCTAssertEqual(wsTicket.statusLine, "HTTP/1.1 403 Forbidden")
        XCTAssertTrue(wsTicket.headers.contains("Content-Type: text/plain; charset=utf-8"), wsTicket.headers)
        XCTAssertLessThan(wsTicket.body.utf8.count, 64)

        // 3. Normal browser GET with invalid token still serves HTML error page with favicon
        let get403 = runReq("GET /s/\(paneID.uuidString.lowercased())?token=bad HTTP/1.1\r\nHost: 127.0.0.1:\(serverPort)\r\n\r\n")
        XCTAssertEqual(get403.statusLine, "HTTP/1.1 403 Forbidden")
        XCTAssertTrue(get403.headers.contains("Content-Type: text/html; charset=utf-8"))
        XCTAssertTrue(get403.body.contains(FeishuWebTerminalIcon.dataURI))

        // 4. HEAD probe with invalid token returns 403 with 0-byte body
        let head403 = runReq("HEAD /s/\(paneID.uuidString.lowercased())?token=bad HTTP/1.1\r\nHost: 127.0.0.1:\(serverPort)\r\n\r\n")
        XCTAssertEqual(head403.statusLine, "HTTP/1.1 403 Forbidden")
        XCTAssertEqual(head403.body, "", "HEAD error probe must not send response body")

        // 5. Close pane -> WS upgrade gets minimal plain-text 410, GET gets HTML 410, HEAD gets empty-body 410
        pane.close()
        let ws410 = runReq(wsUpgradeReq(path: "/s/\(paneID.uuidString.lowercased())/?\(validQuery)"))
        XCTAssertEqual(ws410.statusLine, "HTTP/1.1 410 Gone")
        XCTAssertTrue(ws410.headers.contains("Content-Type: text/plain; charset=utf-8"), ws410.headers)
        XCTAssertFalse(ws410.body.contains("<html"))
        XCTAssertLessThan(ws410.body.utf8.count, 64)

        let get410 = runReq("GET /s/\(paneID.uuidString.lowercased())?\(validQuery) HTTP/1.1\r\nHost: 127.0.0.1:\(serverPort)\r\n\r\n")
        XCTAssertEqual(get410.statusLine, "HTTP/1.1 410 Gone")
        XCTAssertTrue(get410.headers.contains("Content-Type: text/html; charset=utf-8"))
        XCTAssertTrue(get410.body.contains(FeishuWebTerminalIcon.dataURI))

        let head410 = runReq("HEAD /s/\(paneID.uuidString.lowercased())?\(validQuery) HTTP/1.1\r\nHost: 127.0.0.1:\(serverPort)\r\n\r\n")
        XCTAssertEqual(head410.statusLine, "HTTP/1.1 410 Gone")
        XCTAssertEqual(head410.body, "", "HEAD 410 probe must not send response body")
    }

    func testWebTerminalReconnectStateMachineScrollbackCapAndDedup() throws {
        let html = FeishuWebTerminalHTMLTemplate.render(
            title: "ReconnectTest",
            hasToken: true,
            wsQueryOverride: "?token=tok123"
        )
        // Responsive scrollback cap: 3000 touch / 10000 desktop (never 50000)
        XCTAssertTrue(html.contains("scrollback:isTouch?3000:10000"), "Template must cap scrollback to 3000 (touch) / 10000 (desktop)")
        XCTAssertFalse(html.contains("scrollback:50000"))

        let sessionJS = try extractUnifiedSessionJS(from: html)

        func makeHarness() throws -> JSContext {
            let ctx = try XCTUnwrap(JSContext())
            ctx.exceptionHandler = { _, exc in
                XCTFail("JS exception: \(exc?.toString() ?? "unknown")")
            }
            ctx.evaluateScript("""
                function makeClassList() {
                  var set = {};
                  return {
                    add: function(c) { set[c] = true; },
                    remove: function(c) { delete set[c]; },
                    contains: function(c) { return !!set[c]; },
                    toggle: function(c, force) { if (force === undefined) { if (set[c]) delete set[c]; else set[c] = true; } else if (force) set[c] = true; else delete set[c]; }
                  };
                }
                function makeElement(id) {
                  var listeners = {};
                  var attrs = {};
                  return {
                    id: id, textContent: '', className: '',
                    classList: makeClassList(),
                    scrollTop: 0, scrollLeft: 0, scrollHeight: 0, clientWidth: 800, clientHeight: 600,
                    setAttribute: function(k, v) { attrs[k] = String(v); },
                    removeAttribute: function(k) { delete attrs[k]; },
                    getAttribute: function(k) { return attrs[k] === undefined ? null : attrs[k]; },
                    addEventListener: function(ev, fn) { (listeners[ev] = listeners[ev] || []).push(fn); },
                    dispatch: function(ev, payload) {
                      var arr = listeners[ev] || [];
                      for (var i = 0; i < arr.length; i++) arr[i](payload || { preventDefault: function(){} });
                    }
                  };
                }
                var el = makeElement('status');
                var _wbBootErrorEl = makeElement('boot-error');
                var _docListeners = {}, _winListeners = {};
                var document = {
                  visibilityState: 'visible',
                  addEventListener: function(ev, fn) { (_docListeners[ev] = _docListeners[ev] || []).push(fn); },
                  dispatch: function(ev) {
                    var arr = _docListeners[ev] || [];
                    for (var i = 0; i < arr.length; i++) arr[i]({});
                  }
                };
                var window = {
                  devicePixelRatio: 1, innerWidth: 800,
                  addEventListener: function(ev, fn) { (_winListeners[ev] = _winListeners[ev] || []).push(fn); },
                  removeEventListener: function() {},
                  dispatch: function(ev, payload) {
                    var arr = _winListeners[ev] || [];
                    for (var i = 0; i < arr.length; i++) arr[i](payload || {});
                  }
                };
                function _wbLogError() {}
                function TextDecoder() {
                  this.decode = function(arr) {
                    var s = '';
                    for (var i = 0; i < arr.length; i++) s += String.fromCharCode(arr[i]);
                    return s;
                  };
                }
                function toBytes(str) {
                  var arr = new Uint8Array(str.length);
                  for (var i = 0; i < str.length; i++) arr[i] = str.charCodeAt(i);
                  return arr;
                }
                var termEvents = { resets: 0, writes: [], resizes: [] };
                function Terminal() {
                  this.cols = 80; this.rows = 24;
                  this.options = { fontSize: 13, lineHeight: 1, letterSpacing: 0, scrollback: 10000 };
                  this.buffer = { active: { type: 'normal', viewportY: 100, baseY: 100 } };
                  this.reset = function() { termEvents.resets++; this.buffer.active = { type: 'normal', viewportY: 0, baseY: 0 }; };
                  this.clear = function() {};
                  this.write = function(d, cb) { termEvents.writes.push(d); if (cb) cb(); };
                  this.resize = function(c, r) { this.cols = c; this.rows = r; termEvents.resizes.push(c + 'x' + r); };
                  this.scrollToLine = function() {};
                  this.scrollToBottom = function() {};
                  this.onData = function() {};
                  this.loadAddon = function() {};
                }
                var _nextTimerId = 1, _timers = {};
                function setTimeout(fn, delay) {
                  var id = _nextTimerId++;
                  _timers[id] = { id: id, fn: fn, delay: delay };
                  return id;
                }
                function clearTimeout(id) { delete _timers[id]; }
                var _sockets = [];
                function WebSocket(url) {
                  this.url = url;
                  this.readyState = 0;
                  this.sent = [];
                  this.send = function(m) { this.sent.push(m); };
                  this.close = function() { this.readyState = 3; };
                  _sockets.push(this);
                }
                var _fetchCalls = [], _nextFetchOutcome = { ok: true, status: 502 };
                var _deferFetch = false, _pendingFetches = [];
                function fetch(url, opts) {
                  var entry = { url: url, opts: opts, onFulfilled: null, onRejected: null };
                  _fetchCalls.push(entry);
                  if (_deferFetch) {
                    _pendingFetches.push(entry);
                    return { then: function(onFulfilled, onRejected) { entry.onFulfilled = onFulfilled; entry.onRejected = onRejected; } };
                  }
                  var outcome = _nextFetchOutcome;
                  return {
                    then: function(onFulfilled, onRejected) {
                      if (outcome.reject) { if (onRejected) onRejected(new Error('net')); }
                      else { if (onFulfilled) onFulfilled({ status: outcome.status }); }
                    }
                  };
                }
                function resolvePendingFetch(index, status) {
                  var entry = _pendingFetches[index];
                  if (entry && entry.onFulfilled) entry.onFulfilled({ status: status });
                }
                function rejectPendingFetch(index) {
                  var entry = _pendingFetches[index];
                  if (entry && entry.onRejected) entry.onRejected(new Error('net'));
                }
                Math.random = function() { return 0.5; };
            """)
            ctx.evaluateScript(sessionJS)
            ctx.evaluateScript("""
                var _host = makeElement('terminal');
                var sess = new FugueTerminalSession({
                  hostEl: _host,
                  isPrimary: true,
                  hasToken: true,
                  urlProvider: function() { return 'ws://127.0.0.1:8080/s/00000000-0000-0000-0000-000000000001/?token=tok123'; },
                  probeUrlProvider: function() { return '/s/00000000-0000-0000-0000-000000000001?token=tok123'; },
                  onOpen: function() { el.textContent = 'connected'; el.className = 'ok'; _wbBootErrorEl.classList.remove('show'); },
                  onClose: function() { el.textContent = 'disconnected'; el.className = 'err'; },
                  onTerminalStop: function(msg) {
                    el.textContent = 'disconnected'; el.className = 'err';
                    _wbBootErrorEl.textContent = msg; _wbBootErrorEl.classList.add('show');
                    _wbBootErrorEl.classList.remove('reconnectable');
                  },
                  onRetryPaused: function() {
                    _wbBootErrorEl.textContent = '连接已断开 · 点击重连';
                    _wbBootErrorEl.classList.add('show'); _wbBootErrorEl.classList.add('reconnectable');
                  },
                  onResumeReconnect: function() { _wbBootErrorEl.classList.remove('show'); }
                });
                _wbBootErrorEl.addEventListener('click', function() { if (sess.retryPaused && !sess.terminalStop) sess.resumeReconnect(0); });
                document.addEventListener('visibilitychange', function() {
                  if (_wbIsHidden()) { sess.clearRetryTimer(); return; }
                  if (!sess.terminalStop) sess.resumeReconnect(100);
                });
                window.addEventListener('online', function() { if (!sess.terminalStop) sess.resumeReconnect(100); });
                window.addEventListener('pageshow', function(e) { if (e && e.persisted === false) return; if (!sess.terminalStop) sess.resumeReconnect(100); });
                window.addEventListener('focus', function() {
                  if (!sess.terminalStop && (sess.retryPaused || sess.retryTimer || (!sess.ws && !sess.probeInFlight))) sess.resumeReconnect(100);
                });
                function fireRetryTimer() {
                  if (!sess.retryTimer || !_timers[sess.retryTimer]) return false;
                  var t = _timers[sess.retryTimer];
                  delete _timers[t.id];
                  t.fn();
                  return true;
                }
                sess.connect();
            """)
            return ctx
        }

        // 1. Terminal close codes 1008 and 4410 stop retrying permanently while keeping #status === 'disconnected'
        do {
            let ctx = try makeHarness()
            ctx.evaluateScript("_sockets[0].readyState = 1; _sockets[0].onopen();")
            XCTAssertEqual(ctx.evaluateScript("el.textContent").toString(), "connected")
            ctx.evaluateScript("_sockets[0].readyState = 3; _sockets[0].onclose({ code: 1008 });")
            XCTAssertTrue(ctx.evaluateScript("sess.terminalStop").toBool())
            XCTAssertEqual(ctx.evaluateScript("el.textContent").toString(), "disconnected")
            XCTAssertEqual(ctx.evaluateScript("_wbBootErrorEl.textContent").toString(), "链接已失效，请从飞书重新打开")
            XCTAssertTrue(ctx.evaluateScript("_wbBootErrorEl.classList.contains('show')").toBool())
            XCTAssertEqual(ctx.evaluateScript("sess.retryTimer").toInt32(), 0)
            XCTAssertEqual(ctx.evaluateScript("_fetchCalls.length").toInt32(), 0)
            ctx.evaluateScript("window.dispatch('online'); window.dispatch('focus'); document.dispatch('visibilitychange');")
            XCTAssertEqual(ctx.evaluateScript("_sockets.length").toInt32(), 1)
        }
        do {
            let ctx = try makeHarness()
            ctx.evaluateScript("_sockets[0].readyState = 1; _sockets[0].onopen(); _sockets[0].readyState = 3; _sockets[0].onclose({ code: 4410 });")
            XCTAssertTrue(ctx.evaluateScript("sess.terminalStop").toBool())
            XCTAssertEqual(ctx.evaluateScript("el.textContent").toString(), "disconnected")
            XCTAssertEqual(ctx.evaluateScript("_wbBootErrorEl.textContent").toString(), "终端窗口已关闭")
            XCTAssertEqual(ctx.evaluateScript("sess.retryTimer").toInt32(), 0)
        }

        // 2. Pre-open 1006 -> HEAD 410 and HEAD 403 stop permanently with proper cache/credentials options
        do {
            let ctx = try makeHarness()
            ctx.evaluateScript("_nextFetchOutcome = { status: 410 }; _sockets[0].readyState = 3; _sockets[0].onclose({ code: 1006 });")
            XCTAssertEqual(ctx.evaluateScript("_fetchCalls.length").toInt32(), 1)
            XCTAssertEqual(ctx.evaluateScript("_fetchCalls[0].opts.method").toString(), "HEAD")
            XCTAssertEqual(ctx.evaluateScript("_fetchCalls[0].opts.cache").toString(), "no-store")
            XCTAssertEqual(ctx.evaluateScript("_fetchCalls[0].opts.credentials").toString(), "same-origin")
            XCTAssertTrue(ctx.evaluateScript("sess.terminalStop").toBool())
            XCTAssertEqual(ctx.evaluateScript("_wbBootErrorEl.textContent").toString(), "终端窗口已关闭")
            XCTAssertEqual(ctx.evaluateScript("sess.retryTimer").toInt32(), 0)
        }
        do {
            let ctx = try makeHarness()
            ctx.evaluateScript("_nextFetchOutcome = { status: 403 }; _sockets[0].readyState = 3; _sockets[0].onclose({ code: 1006 });")
            XCTAssertTrue(ctx.evaluateScript("sess.terminalStop").toBool())
            XCTAssertEqual(ctx.evaluateScript("_wbBootErrorEl.textContent").toString(), "链接已失效，请从飞书重新打开")
            XCTAssertEqual(ctx.evaluateScript("sess.retryTimer").toInt32(), 0)
        }

        // 3. Exponential backoff (1s->2s->4s->8s->15s->30s cap), HEAD probe cap, 20-failure pause, visibility pause/resume
        do {
            let ctx = try makeHarness()
            XCTAssertEqual(ctx.evaluateScript("FugueTerminalSession.backoffDelayMs(1, 0)").toInt32(), 800)
            XCTAssertEqual(ctx.evaluateScript("FugueTerminalSession.backoffDelayMs(1, 1)").toInt32(), 1200)
            XCTAssertEqual(ctx.evaluateScript("FugueTerminalSession.backoffDelayMs(6, 0)").toInt32(), 24000)
            XCTAssertEqual(ctx.evaluateScript("FugueTerminalSession.backoffDelayMs(6, 1)").toInt32(), 36000)

            var scheduledDelays: [Int32] = []
            ctx.evaluateScript("_nextFetchOutcome = { status: 502 };")
            for i in 0..<20 {
                ctx.evaluateScript("_sockets[_sockets.length - 1].readyState = 3; _sockets[_sockets.length - 1].onclose({ code: 1006 });")
                if i < 19 {
                    let delay = ctx.evaluateScript("_timers[sess.retryTimer].delay").toInt32()
                    scheduledDelays.append(delay)
                    XCTAssertTrue(ctx.evaluateScript("fireRetryTimer()").toBool())
                }
            }
            XCTAssertEqual(Array(scheduledDelays.prefix(7)), [1000, 2000, 4000, 8000, 15000, 30000, 30000])
            XCTAssertEqual(ctx.evaluateScript("_fetchCalls.length").toInt32(), 2)
            XCTAssertTrue(ctx.evaluateScript("sess.retryPaused").toBool())
            XCTAssertFalse(ctx.evaluateScript("sess.terminalStop").toBool())
            XCTAssertEqual(ctx.evaluateScript("sess.retryTimer").toInt32(), 0)
            XCTAssertEqual(ctx.evaluateScript("el.textContent").toString(), "disconnected")
            XCTAssertEqual(ctx.evaluateScript("_wbBootErrorEl.textContent").toString(), "连接已断开 · 点击重连")
            XCTAssertTrue(ctx.evaluateScript("_wbBootErrorEl.classList.contains('reconnectable')").toBool())

            let countBeforeClick = ctx.evaluateScript("_sockets.length").toInt32()
            ctx.evaluateScript("_wbBootErrorEl.dispatch('click');")
            XCTAssertEqual(ctx.evaluateScript("_sockets.length").toInt32(), countBeforeClick + 1)
            XCTAssertFalse(ctx.evaluateScript("sess.retryPaused").toBool())
            XCTAssertEqual(ctx.evaluateScript("sess.failCount").toInt32(), 0)

            ctx.evaluateScript("_sockets[_sockets.length - 1].readyState = 3; _sockets[_sockets.length - 1].onclose({ code: 1001 });")
            XCTAssertNotEqual(ctx.evaluateScript("sess.retryTimer").toInt32(), 0)
            ctx.evaluateScript("document.visibilityState = 'hidden'; document.dispatch('visibilitychange');")
            XCTAssertEqual(ctx.evaluateScript("sess.retryTimer").toInt32(), 0)

            ctx.evaluateScript("document.visibilityState = 'visible'; document.dispatch('visibilitychange');")
            XCTAssertEqual(ctx.evaluateScript("_timers[sess.retryTimer].delay").toInt32(), 100)
            XCTAssertEqual(ctx.evaluateScript("sess.failCount").toInt32(), 0)
        }

        // 4. Scrollback dedup on reconnect: term.reset() runs ONCE before fresh binary snapshot (not on text control frames!)
        do {
            let ctx = try makeHarness()
            ctx.evaluateScript("""
                var s1 = _sockets[0];
                s1.readyState = 1; s1.onopen();
                s1.onmessage({ data: '{"botmux":"terminal.write","write":true}' });
                s1.onmessage({ data: '{"fugue":"wt.control","type":"grid_pin","cols":80,"rows":24}' });
                s1.onmessage({ data: toBytes('\\x1b[2J\\x1b[Hinitial-snapshot') });
                s1.onmessage({ data: toBytes('live-1') });
            """)
            XCTAssertEqual(ctx.evaluateScript("termEvents.resets").toInt32(), 0, "Initial connect must not call term.reset()")
            XCTAssertEqual(ctx.evaluateScript("termEvents.writes.length").toInt32(), 2)

            ctx.evaluateScript("""
                sess.term.buffer.active = { type: 'alternate', viewportY: 0, baseY: 0 };
                sess.initialFollow = false;
                s1.readyState = 3; s1.onclose({ code: 1001 });
                fireRetryTimer();
                var s2 = _sockets[1];
                s2.readyState = 1; s2.onopen();
                s2.onmessage({ data: '{"botmux":"terminal.write","write":true}' });
                s2.onmessage({ data: '{"fugue":"wt.control","type":"grid_pin","cols":80,"rows":24}' });
            """)
            // Control text frames alone must NOT reset yet (avoids blank flash before snapshot arrives)
            XCTAssertEqual(ctx.evaluateScript("termEvents.resets").toInt32(), 0)

            ctx.evaluateScript("""
                s2.onmessage({ data: toBytes('\\x1b[2J\\x1b[Hfresh-snapshot') });
                s2.onmessage({ data: toBytes('live-2') });
            """)
            XCTAssertEqual(ctx.evaluateScript("termEvents.resets").toInt32(), 1, "Reconnect must call term.reset() once before writing fresh binary snapshot")
            XCTAssertTrue(ctx.evaluateScript("sess.initialFollow").toBool())
            XCTAssertEqual(ctx.evaluateScript("termEvents.writes[2]").toString(), "\u{1B}[2J\u{1B}[Hfresh-snapshot")
            XCTAssertEqual(ctx.evaluateScript("termEvents.writes[3]").toString(), "live-2")
        }

        // 5. Async HEAD probe races + pageshow(persisted) + focus resume without visibilitychange
        do {
            let ctx = try makeHarness()
            ctx.evaluateScript("_deferFetch = true;")
            ctx.evaluateScript("_sockets[0].readyState = 3; _sockets[0].onclose({ code: 1006 });")
            XCTAssertEqual(ctx.evaluateScript("_pendingFetches.length").toInt32(), 1)
            XCTAssertTrue(ctx.evaluateScript("sess.probeInFlight").toBool())

            ctx.evaluateScript("window.dispatch('pageshow', { persisted: false });")
            XCTAssertTrue(ctx.evaluateScript("sess.probeInFlight").toBool())
            XCTAssertEqual(ctx.evaluateScript("sess.retryTimer").toInt32(), 0)

            ctx.evaluateScript("window.dispatch('online');")
            XCTAssertEqual(ctx.evaluateScript("_timers[sess.retryTimer].delay").toInt32(), 100)
            let timerBeforeStaleResolve = ctx.evaluateScript("sess.retryTimer").toInt32()

            ctx.evaluateScript("resolvePendingFetch(0, 502);")
            XCTAssertEqual(ctx.evaluateScript("sess.retryTimer").toInt32(), timerBeforeStaleResolve)
            XCTAssertEqual(ctx.evaluateScript("_timers[sess.retryTimer].delay").toInt32(), 100)
            XCTAssertEqual(ctx.evaluateScript("sess.failCount").toInt32(), 0)

            XCTAssertTrue(ctx.evaluateScript("fireRetryTimer()").toBool())
            XCTAssertEqual(ctx.evaluateScript("_sockets.length").toInt32(), 2)
            ctx.evaluateScript("_sockets[1].readyState = 3; _sockets[1].onclose({ code: 1006 });")
            XCTAssertEqual(ctx.evaluateScript("_pendingFetches.length").toInt32(), 2)
            XCTAssertTrue(ctx.evaluateScript("sess.probeInFlight").toBool())

            ctx.evaluateScript("window.dispatch('pageshow', { persisted: true });")
            XCTAssertTrue(ctx.evaluateScript("fireRetryTimer()").toBool())
            ctx.evaluateScript("_sockets[2].readyState = 3; _sockets[2].onclose({ code: 1006 });")
            XCTAssertEqual(ctx.evaluateScript("_pendingFetches.length").toInt32(), 3)
            XCTAssertTrue(ctx.evaluateScript("sess.probeInFlight").toBool())

            ctx.evaluateScript("rejectPendingFetch(1);")
            XCTAssertTrue(ctx.evaluateScript("sess.probeInFlight").toBool())
            XCTAssertEqual(ctx.evaluateScript("sess.retryTimer").toInt32(), 0)

            ctx.evaluateScript("resolvePendingFetch(2, 502);")
            XCTAssertFalse(ctx.evaluateScript("sess.probeInFlight").toBool())
            XCTAssertEqual(ctx.evaluateScript("_timers[sess.retryTimer].delay").toInt32(), 1000)

            ctx.evaluateScript("document.visibilityState = 'hidden'; document.dispatch('visibilitychange');")
            XCTAssertEqual(ctx.evaluateScript("sess.retryTimer").toInt32(), 0)
            ctx.evaluateScript("document.visibilityState = 'visible'; window.dispatch('focus');")
            XCTAssertEqual(ctx.evaluateScript("_timers[sess.retryTimer].delay").toInt32(), 100)
        }
    }

    func testLiveStreamRelayLeadingEdgeBurstCoalescingUTF8SafetyAndResizeOrdering() {
        // 1. Leading edge immediate send + 10ms burst coalescing + consecutive resize collapsing + output/resize ordering
        do {
            let framesBox = AtomicBox<[FeishuWebTerminalServer.LiveStreamFrame]>([])
            let leadingSent = DispatchSemaphore(value: 0)
            let burstFlushed = DispatchSemaphore(value: 0)
            let relay = FeishuWebTerminalServer.LiveStreamRelay(
                coalesceWindow: 0.025,
                coalesceMaxBytes: 64 * 1024,
                sendFrame: { frame in
                    framesBox.value.append(frame)
                    if framesBox.value.count == 1 {
                        leadingSent.signal()
                    }
                    if case .ptyOutput(let data) = frame, String(decoding: data, as: UTF8.self).contains("END_BURST") {
                        burstFlushed.signal()
                    }
                    return true
                }
            )
            defer { relay.stop() }
            XCTAssertTrue(relay.flushAndBeginLiveStreaming(pinFixedGrid: true))

            let t0 = ProcessInfo.processInfo.systemUptime
            relay.enqueueOutput(Data("A".utf8))
            XCTAssertEqual(leadingSent.wait(timeout: .now() + 0.5), .success)
            let leadingLatency = ProcessInfo.processInfo.systemUptime - t0
            XCTAssertLessThan(leadingLatency, 0.020, "Leading-edge interactive output must not wait for burst window")
            XCTAssertEqual(framesBox.value, [.ptyOutput(Data("A".utf8))])

            let cjkBytes = Array("中文🚀".utf8)
            relay.enqueueOutput(Data(cjkBytes[0..<2]))
            relay.enqueueOutput(Data(cjkBytes[2..<5]))
            relay.enqueueOutput(Data(cjkBytes[5..<8]))
            relay.enqueueOutput(Data(cjkBytes[8..<10]))
            relay.enqueueResize(cols: 90, rows: 30)
            relay.enqueueResize(cols: 120, rows: 40)
            relay.enqueueOutput(Data("tail-".utf8))
            relay.enqueueOutput(Data("END_BURST".utf8))

            XCTAssertEqual(burstFlushed.wait(timeout: .now() + 1.0), .success)
            XCTAssertEqual(framesBox.value, [
                .ptyOutput(Data("A".utf8)),
                .ptyOutput(Data("中文🚀".utf8)),
                .control(FeishuWebTerminalServer.ControlMessage.gridPin(cols: 120, rows: 40).jsonText),
                .ptyOutput(Data("tail-END_BURST".utf8))
            ])
        }

        // 2. Multi-byte UTF-8 split across leading-edge flush boundary stays intact (zero U+FFFD)
        do {
            let framesBox = AtomicBox<[String]>([])
            let gotFinal = DispatchSemaphore(value: 0)
            let relay = FeishuWebTerminalServer.LiveStreamRelay(
                coalesceWindow: 0.015,
                coalesceMaxBytes: 64 * 1024,
                sendFrame: { frame in
                    if case .ptyOutput(let data) = frame {
                        let text = String(decoding: data, as: UTF8.self)
                        framesBox.value.append(text)
                        if text.contains("🎉") { gotFinal.signal() }
                    }
                    return true
                }
            )
            defer { relay.stop() }
            XCTAssertTrue(relay.flushAndBeginLiveStreaming(pinFixedGrid: true))

            let payload = Array("hi🎉".utf8)
            relay.enqueueOutput(Data(payload[0..<4]))
            usleep(5_000)
            relay.enqueueOutput(Data(payload[4..<6]))
            XCTAssertEqual(gotFinal.wait(timeout: .now() + 1.0), .success)
            XCTAssertEqual(framesBox.value.joined(), "hi🎉")
            XCTAssertFalse(framesBox.value.joined().contains("\u{FFFD}"))
        }

        // 3. Size threshold (>= coalesceMaxBytes) flushes immediately without waiting for burst timer
        do {
            let framesBox = AtomicBox<[Data]>([])
            let firstSent = DispatchSemaphore(value: 0)
            let gotSecond = DispatchSemaphore(value: 0)
            let relay = FeishuWebTerminalServer.LiveStreamRelay(
                coalesceWindow: 0.500,
                coalesceMaxBytes: 1024,
                sendFrame: { frame in
                    if case .ptyOutput(let data) = frame {
                        framesBox.value.append(data)
                        if framesBox.value.count == 1 { firstSent.signal() }
                        if framesBox.value.count >= 2 { gotSecond.signal() }
                    }
                    return true
                }
            )
            defer { relay.stop() }
            XCTAssertTrue(relay.flushAndBeginLiveStreaming(pinFixedGrid: true))

            relay.enqueueOutput(Data("lead".utf8))
            XCTAssertEqual(firstSent.wait(timeout: .now() + 0.5), .success)
            let t0 = ProcessInfo.processInfo.systemUptime
            relay.enqueueOutput(Data(repeating: UInt8(ascii: "x"), count: 600))
            relay.enqueueOutput(Data(repeating: UInt8(ascii: "y"), count: 600))
            XCTAssertEqual(gotSecond.wait(timeout: .now() + 0.3), .success)
            XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - t0, 0.15)
            XCTAssertEqual(framesBox.value.count, 2)
            XCTAssertEqual(framesBox.value[1].count, 1200)
        }

        // 4. Buffered handshake flush merges consecutive .output events (and collapses consecutive resizes)
        do {
            let framesBox = AtomicBox<[FeishuWebTerminalServer.LiveStreamFrame]>([])
            let relay = FeishuWebTerminalServer.LiveStreamRelay(
                sendFrame: { frame in
                    framesBox.value.append(frame)
                    return true
                }
            )
            defer { relay.stop() }
            relay.enqueueOutput(Data("hello ".utf8))
            relay.enqueueOutput(Data("world".utf8))
            relay.enqueueResize(cols: 80, rows: 24)
            relay.enqueueResize(cols: 100, rows: 30)
            relay.enqueueOutput(Data("!".utf8))
            XCTAssertTrue(relay.flushAndBeginLiveStreaming(pinFixedGrid: true))
            XCTAssertEqual(framesBox.value, [
                .ptyOutput(Data("hello world".utf8)),
                .control(FeishuWebTerminalServer.ControlMessage.gridPin(cols: 100, rows: 30).jsonText),
                .ptyOutput(Data("!".utf8))
            ])
        }

        // 5. stop() cancels armed burst timer cleanly so no frames fire afterward
        do {
            let framesBox = AtomicBox<[FeishuWebTerminalServer.LiveStreamFrame]>([])
            let leadingSent = DispatchSemaphore(value: 0)
            let relay = FeishuWebTerminalServer.LiveStreamRelay(
                coalesceWindow: 0.040,
                sendFrame: { frame in
                    framesBox.value.append(frame)
                    if framesBox.value.count == 1 { leadingSent.signal() }
                    return true
                }
            )
            XCTAssertTrue(relay.flushAndBeginLiveStreaming(pinFixedGrid: true))
            relay.enqueueOutput(Data("first".utf8))
            XCTAssertEqual(leadingSent.wait(timeout: .now() + 0.5), .success)
            relay.enqueueOutput(Data("should-be-cancelled".utf8))
            relay.stop()
            usleep(70_000)
            XCTAssertEqual(framesBox.value, [.ptyOutput(Data("first".utf8))])
        }

        // 6. Slow-client backpressure trips onSlowClient, cancels armed burst timer, and ignores later enqueues
        do {
            let framesBox = AtomicBox<[FeishuWebTerminalServer.LiveStreamFrame]>([])
            let leadingSent = DispatchSemaphore(value: 0)
            let slowClientCalls = AtomicBox<Int>(0)
            let relay = FeishuWebTerminalServer.LiveStreamRelay(
                coalesceWindow: 0.050,
                coalesceMaxBytes: 64 * 1024,
                maxLivePendingBytes: 512,
                sendFrame: { frame in
                    framesBox.value.append(frame)
                    if framesBox.value.count == 1 { leadingSent.signal() }
                    return true
                },
                onSlowClient: {
                    slowClientCalls.value += 1
                }
            )
            defer { relay.stop() }
            XCTAssertTrue(relay.flushAndBeginLiveStreaming(pinFixedGrid: true))

            relay.enqueueOutput(Data("lead".utf8))
            XCTAssertEqual(leadingSent.wait(timeout: .now() + 0.5), .success)

            relay.enqueueOutput(Data(repeating: UInt8(ascii: "a"), count: 300))
            relay.enqueueOutput(Data(repeating: UInt8(ascii: "b"), count: 300))
            XCTAssertEqual(slowClientCalls.value, 1, "Exceeding maxLivePendingBytes must trigger onSlowClient")

            relay.enqueueOutput(Data("after-drop".utf8))
            relay.enqueueResize(cols: 100, rows: 30)
            usleep(80_000)
            XCTAssertEqual(framesBox.value, [.ptyOutput(Data("lead".utf8))])
            XCTAssertEqual(slowClientCalls.value, 1)
        }
    }

    // MARK: - P0 Security & Socket Correctness Regression Tests

    func testHTMLTemplateSinglePassBlocksOSCTitlePlaceholderInjectionAndIncludesSRI() throws {
        let maliciousTitle = "__NAV_TOKEN__ __WS_QUERY__ __FAVICON__ __HAS_TOKEN__ </title><script>alert(1)</script>"
        let wsSecret = "ws_secret_token_abc123"
        let navSecret = "nav_secret_token_xyz789"
        let html = FeishuWebTerminalHTMLTemplate.render(
            title: maliciousTitle,
            hasToken: true,
            mobileInputMode: "buffer",
            wsQueryOverride: "?token=\(wsSecret)",
            navToken: navSecret
        )

        guard let titleStart = html.range(of: "<title>"),
              let titleEnd = html.range(of: "</title>", range: titleStart.upperBound..<html.endIndex) else {
            return XCTFail("Missing <title> tag in rendered HTML")
        }
        let titleContent = String(html[titleStart.upperBound..<titleEnd.lowerBound])
        XCTAssertFalse(titleContent.contains(navSecret), "OSC title must never leak NAV token into <title>")
        XCTAssertFalse(titleContent.contains(wsSecret), "OSC title must never leak WS token into <title>")
        XCTAssertFalse(titleContent.contains("data:image/svg+xml"), "OSC title must never expand __FAVICON__")
        XCTAssertTrue(titleContent.contains("__NAV_TOKEN__"), "Placeholder text in title should remain literal")
        XCTAssertTrue(titleContent.contains("&lt;/title&gt;&lt;script&gt;alert(1)&lt;/script&gt;"))

        // Intended script slots still receive their exact JSON-encoded values
        XCTAssertTrue(html.contains(#"var _wbWsQuery="?token=\#(wsSecret)";"#))
        XCTAssertTrue(html.contains(#"var NAV="\#(navSecret)";"#))
        // fugue-server's pages come with their first tree; this server's ask for it.
        XCTAssertTrue(html.contains("var __TREE__=null;"))

        // Dead legacy placeholders and truncated title placeholder are gone
        for dead in ["__TITLE_PREFIX__", "__SESSIO", "__PLATFORM_READONLY__", "__REMOTE_SCROLL__", "__LOCAL_BACKEND__", "__RO_REMOTE_SCROLL__", "__SRI_XTERM_JS__"] {
            XCTAssertFalse(html.contains(dead), "Rendered HTML should not contain dead or unexpanded placeholder \(dead)")
        }

        // All 7 bundled local xterm assets serve offline from `/_assets/` with SRI injected from FeishuWebTerminalAssets.descriptors
        XCTAssertFalse(html.contains("cdn.jsdelivr.net"), "Web Terminal must not depend on external jsDelivr CDN")
        // The symbols font is a CSS font load, which takes no SRI: the app's own font from the same
        // origin (WebShellServerAssetsTests checks it).
        XCTAssertTrue(html.contains("@font-face{font-family:SymbolsNF;src:url(/_assets/\(FeishuWebTerminalAssets.symbolsFontFilename))"))
        // Deck mode's switch shows the Fugue and Fugue Agents icons: images, which take no SRI.
        let switchLines = html.components(separatedBy: "\n").filter { $0.hasPrefix(#"<div id="mode-switch""#) }
        XCTAssertEqual(switchLines.count, 1)
        XCTAssertTrue(switchLines.allSatisfy { $0.contains(#"src="/_assets/app-terminal.png""#) && $0.contains(#"src="/_assets/app-deck.png""#) && !$0.contains("<script") })
        // The home screen's icon is an image too (fugue-server serves it; this server answers 404 and
        // the browser falls back to its own).
        let touchLines = html.components(separatedBy: "\n").filter { $0.hasPrefix(#"<link rel="apple-touch-icon""#) }
        XCTAssertEqual(touchLines, [#"<link rel="apple-touch-icon" href="/_assets/touch-icon.png">"#])
        let localAssetLines = html.components(separatedBy: "\n").filter { $0.contains("/_assets/") && !$0.hasPrefix("@font-face") && !$0.hasPrefix(#"<div id="mode-switch""#) && !$0.hasPrefix(#"<link rel="apple-touch-icon""#) }
        XCTAssertEqual(localAssetLines.count, 7)
        for line in localAssetLines {
            XCTAssertTrue(line.contains(#"integrity="sha384-"#), "Missing SRI integrity on: \(line)")
            XCTAssertTrue(line.contains(#"crossorigin="anonymous""#), "Missing crossorigin on: \(line)")
        }
        for (_, desc) in FeishuWebTerminalAssets.descriptors {
            // addon-search loads on the page's first ⌘F, the palette on its first use and the sounds
            // when one first plays: their SRI is a script value, not a tag's.
            if desc.filename == "addon-search.min.js" || desc.filename == FeishuWebTerminalAssets.paletteFilename
                || desc.filename == FeishuWebTerminalAssets.soundsFilename {
                XCTAssertTrue(html.contains(#""\#(desc.integrity)""#), "Expected injected SRI for \(desc.filename)")
                continue
            }
            XCTAssertTrue(html.contains(#"integrity="\#(desc.integrity)""#), "Expected injected SRI for \(desc.filename)")
        }
    }

    @MainActor
    func testWebSocketCSWSHOriginValidationSecurityHeadersSecureCookieAndDuplicateCookies() throws {
        _ = NSApplication.shared
        let originalShell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        let suite = TestDefaults.name("FugueWTCSWSH-" + UUID().uuidString)
        let defaults = TestDefaults.suite(suite)!
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        defer {
            model.closeAll()
            if let originalShell { setenv("SHELL", originalShell, 1) } else { unsetenv("SHELL") }
            defaults.removeTestSuite(named: suite)
        }

        let paneID = model.tabs[0].focused
        let server = FeishuWebTerminalServer { [weak model] id in
            guard let model, !model.isClosed, let found = model.panes[id], !found.isClosed else { return nil }
            return (pane: found, title: "CSWSH")
        }
        try server.start(bindAddress: "127.0.0.1")
        defer { server.stop() }
        let serverPort = server.port

        func runReq(_ raw: String) -> (statusLine: String, headers: String, body: String) {
            let box = AtomicBox<(String, String, String)?>(nil)
            let sem = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                box.value = Self.rawHTTPRequest(port: serverPort, rawRequest: raw)
                sem.signal()
            }
            while sem.wait(timeout: .now()) == .timedOut {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            return box.value ?? ("", "", "")
        }

        // 1. Redeem ticket over loopback with X-Forwarded-Proto: https -> Secure cookie + X-Frame-Options + CSP
        let ticketLink = try XCTUnwrap(server.issueOneTimeTicketLink(paneID: paneID, writable: true))
        let ticketQuery = try XCTUnwrap(URLComponents(string: ticketLink.url)?.percentEncodedQuery)
        let pageResp = runReq([
            "GET /s/\(paneID.uuidString.lowercased())?\(ticketQuery) HTTP/1.1",
            "Host: 127.0.0.1:\(serverPort)",
            "X-Forwarded-Proto: https",
            "",
            ""
        ].joined(separator: "\r\n"))
        XCTAssertEqual(pageResp.statusLine, "HTTP/1.1 200 OK")
        XCTAssertTrue(pageResp.headers.contains("X-Frame-Options: DENY"), pageResp.headers)
        XCTAssertTrue(pageResp.headers.contains("Content-Security-Policy:"), pageResp.headers)
        XCTAssertTrue(pageResp.headers.contains("frame-ancestors 'none'"), pageResp.headers)
        XCTAssertTrue(pageResp.headers.contains("; Secure;"), "Expected Secure attribute when X-Forwarded-Proto: https: \(pageResp.headers)")

        // Extract session cookie
        let setCookieLine = try XCTUnwrap(pageResp.headers.components(separatedBy: "\r\n").first { $0.hasPrefix("Set-Cookie: ") })
        let cookiePair = String(setCookieLine.dropFirst("Set-Cookie: ".count).split(separator: ";").first ?? "")
        XCTAssertTrue(cookiePair.hasPrefix("fugue_wt_"))

        // 2. Duplicate Cookie headers are merged properly on HTTP GET
        let dupCookieResp = runReq([
            "GET /s/\(paneID.uuidString.lowercased()) HTTP/1.1",
            "Host: 127.0.0.1:\(serverPort)",
            "Cookie: unrelated=1",
            "Cookie: \(cookiePair)",
            "",
            ""
        ].joined(separator: "\r\n"))
        XCTAssertEqual(dupCookieResp.statusLine, "HTTP/1.1 200 OK", dupCookieResp.headers)

        func cookieWSUpgrade(origin: String?) -> String {
            var lines = [
                "GET /s/\(paneID.uuidString.lowercased()) HTTP/1.1",
                "Host: 127.0.0.1:\(serverPort)",
                "Upgrade: websocket",
                "Connection: Upgrade",
                "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==",
                "Sec-WebSocket-Version: 13",
                "Cookie: \(cookiePair)"
            ]
            if let origin { lines.append("Origin: \(origin)") }
            lines.append("")
            lines.append("")
            return lines.joined(separator: "\r\n")
        }

        // 3. Cross-origin cookie-authenticated WS upgrade MUST be rejected (CSWSH blocked)
        let crossOriginWS = runReq(cookieWSUpgrade(origin: "https://evil.example"))
        XCTAssertEqual(crossOriginWS.statusLine, "HTTP/1.1 403 Forbidden", crossOriginWS.headers)

        // 4. Missing Origin on cookie-authenticated WS upgrade MUST be rejected
        let missingOriginCookieWS = runReq(cookieWSUpgrade(origin: nil))
        XCTAssertEqual(missingOriginCookieWS.statusLine, "HTTP/1.1 403 Forbidden", missingOriginCookieWS.headers)

        // 5. Same-origin cookie-authenticated WS upgrade MUST succeed (101)
        let sameOriginWSReq = cookieWSUpgrade(origin: "http://127.0.0.1:\(serverPort)")
        let wsDone = DispatchSemaphore(value: 0)
        let upgradedBox = AtomicBox<Bool>(false)
        DispatchQueue.global().async {
            let fd = Self.connect(serverPort)
            defer {
                if fd >= 0 { Darwin.close(fd) }
                wsDone.signal()
            }
            guard fd >= 0 else { return }
            _ = sameOriginWSReq.withCString { Darwin.write(fd, $0, strlen($0)) }
            upgradedBox.value = Self.statusLine(of: fd).contains("101 Switching Protocols")
        }
        while wsDone.wait(timeout: .now()) == .timedOut {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(upgradedBox.value, "Same-origin cookie WS upgrade should succeed")

        // 6. X-Forwarded-Host is only trusted for loopback peers; constantTimeEqual works accurately
        XCTAssertFalse(
            FeishuWebTerminalServer.isValidOrigin(
                "https://spoofed.example",
                headers: ["host": "192.168.1.5:8080", "x-forwarded-host": "spoofed.example"],
                trustForwardedHost: false
            )
        )
        XCTAssertTrue(
            FeishuWebTerminalServer.isValidOrigin(
                "https://relay.example",
                headers: ["host": "127.0.0.1:8080", "x-forwarded-host": "relay.example"],
                trustForwardedHost: true
            )
        )
        XCTAssertTrue(FeishuWebTerminalServer.constantTimeEqual("abc123", "abc123"))
        XCTAssertFalse(FeishuWebTerminalServer.constantTimeEqual("abc123", "abc124"))
        XCTAssertFalse(FeishuWebTerminalServer.constantTimeEqual("abc", "abcd"))
    }

    @MainActor
    func testReadHTTPHeaders32KBBoundaryAndSlowlorisTotalDeadline() throws {
        _ = NSApplication.shared
        let originalShell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        let suite = TestDefaults.name("FugueWTHeaders-" + UUID().uuidString)
        let defaults = TestDefaults.suite(suite)!
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        defer {
            model.closeAll()
            if let originalShell { setenv("SHELL", originalShell, 1) } else { unsetenv("SHELL") }
            defaults.removeTestSuite(named: suite)
        }

        let paneID = model.tabs[0].focused
        let server = FeishuWebTerminalServer { [weak model] id in
            guard let model, !model.isClosed, let found = model.panes[id], !found.isClosed else { return nil }
            return (pane: found, title: "BoundaryTest")
        }
        server.httpHeaderReadTimeout = 0.35
        try server.start(bindAddress: "127.0.0.1")
        defer { server.stop() }
        let serverPort = server.port

        let link = try XCTUnwrap(server.issueLink(paneID: paneID, writable: false))
        let parsed = try XCTUnwrap(URLComponents(string: link.url))
        let target = parsed.path + "?" + (parsed.percentEncodedQuery ?? "")

        // 1. Headers just under 32 KB + trailing payload pushing total received >= 32 KB in the chunk containing \r\n\r\n
        var headerLines = [
            "GET \(target) HTTP/1.1",
            "Host: 127.0.0.1:\(serverPort)"
        ]
        let padValue = String(repeating: "A", count: 1000)
        for i in 0..<30 {
            headerLines.append("X-Pad-\(i): \(padValue)")
        }
        let rawHead = headerLines.joined(separator: "\r\n") + "\r\n\r\n"
        XCTAssertLessThan(rawHead.utf8.count, 32_768)
        let trailingPad = String(repeating: "B", count: 4096)
        let combinedRequest = rawHead + trailingPad
        XCTAssertGreaterThan(combinedRequest.utf8.count, 32_768)

        let boundaryBox = AtomicBox<(String, String, String)?>(nil)
        let boundarySem = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            boundaryBox.value = Self.rawHTTPRequest(port: serverPort, rawRequest: combinedRequest)
            boundarySem.signal()
        }
        while boundarySem.wait(timeout: .now()) == .timedOut {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(boundaryBox.value?.0, "HTTP/1.1 200 OK", "Valid <32KB headers with trailing bytes pushing buffer >=32KB must not be dropped")

        // 2. Slowloris trickling 1 byte every 60ms must be cut off by total header-read deadline (~0.35s)
        let slowSem = DispatchSemaphore(value: 0)
        let slowElapsedBox = AtomicBox<TimeInterval>(99)
        let slowClosedBox = AtomicBox<Bool>(false)
        DispatchQueue.global().async {
            let fd = Self.connect(serverPort)
            defer {
                if fd >= 0 { Darwin.close(fd) }
                slowSem.signal()
            }
            guard fd >= 0 else { return }
            let start = ProcessInfo.processInfo.systemUptime
            let drip = Array("GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Slow: ".utf8)
            for byte in drip {
                var b = byte
                _ = Darwin.write(fd, &b, 1)
                var pfd = pollfd(fd: fd, events: Int16(POLLIN | POLLHUP), revents: 0)
                if Darwin.poll(&pfd, 1, 60) > 0 {
                    var tmp: UInt8 = 0
                    let n = Darwin.read(fd, &tmp, 1)
                    if n <= 0 {
                        slowClosedBox.value = true
                        slowElapsedBox.value = ProcessInfo.processInfo.systemUptime - start
                        return
                    }
                }
            }
            slowElapsedBox.value = ProcessInfo.processInfo.systemUptime - start
        }
        while slowSem.wait(timeout: .now()) == .timedOut {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(slowClosedBox.value, "Slowloris client must be disconnected before completing headers")
        XCTAssertLessThan(slowElapsedBox.value, 1.5, "Slowloris disconnect took too long: \(slowElapsedBox.value)s")
    }

    @MainActor
    func testWebSocketRejectsFragmentedControlOversizedControlAndInterleavedDataFrames() throws {
        _ = NSApplication.shared
        let originalShell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        let suite = TestDefaults.name("FugueWTRFC6455-" + UUID().uuidString)
        let defaults = TestDefaults.suite(suite)!
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        defer {
            model.closeAll()
            if let originalShell { setenv("SHELL", originalShell, 1) } else { unsetenv("SHELL") }
            defaults.removeTestSuite(named: suite)
        }

        let paneID = model.tabs[0].focused
        let server = FeishuWebTerminalServer { [weak model] id in
            guard let model, !model.isClosed, let found = model.panes[id], !found.isClosed else { return nil }
            return (pane: found, title: "RFC6455")
        }
        try server.start(bindAddress: "127.0.0.1")
        defer { server.stop() }
        let serverPort = server.port
        let link = try XCTUnwrap(server.issueLink(paneID: paneID, writable: true))
        let parsed = try XCTUnwrap(URLComponents(string: link.url))
        let wsPath = parsed.path + "/?" + (parsed.percentEncodedQuery ?? "")

        func assertClosesWith1002(sending rawFrames: Data, label: String) {
            let done = DispatchSemaphore(value: 0)
            let closeCodeBox = AtomicBox<UInt16?>(nil)
            DispatchQueue.global().async {
                defer { done.signal() }
                guard let client = Self.openWebSocket(port: serverPort, path: wsPath) else { return }
                defer { Darwin.close(client.fd) }
                rawFrames.withUnsafeBytes { raw in
                    if let base = raw.baseAddress {
                        _ = Darwin.write(client.fd, base, raw.count)
                    }
                }
                var buf = client.trailing
                while let (op, payload) = Self.readNextWSFrame(fd: client.fd, buffer: &buf) {
                    if op == 0x8, payload.count >= 2 {
                        closeCodeBox.value = (UInt16(payload[payload.startIndex]) << 8) | UInt16(payload[payload.startIndex + 1])
                        break
                    }
                }
            }
            while done.wait(timeout: .now()) == .timedOut {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            XCTAssertEqual(closeCodeBox.value, 1002, "\(label) must trigger RFC 6455 close 1002")
        }

        let mask: [UInt8] = [0x11, 0x22, 0x33, 0x44]
        // 1. Fragmented Ping (FIN=0, opcode=0x9)
        let fragPing = Data([0x09, 0x80] + mask)
        assertClosesWith1002(sending: fragPing, label: "Fragmented ping")

        // 2. Oversized Ping (opcode=0x9, 126-byte payload)
        var bigPing = Data([0x89, 0xFE, 0x00, 126])
        bigPing.append(contentsOf: mask)
        bigPing.append(Data(repeating: 0x41, count: 126))
        assertClosesWith1002(sending: bigPing, label: "Oversized control frame")

        // 3. Interleaved Text frame inside unfinished fragmented Text message
        var interleaved = Data([0x01, 0x81]) // FIN=0, opcode=0x1, len=1
        interleaved.append(contentsOf: mask)
        interleaved.append(UInt8(ascii: "{") ^ mask[0])
        interleaved.append(contentsOf: [0x81, 0x81]) // FIN=1, opcode=0x1 (illegal while fragmented!)
        interleaved.append(contentsOf: mask)
        interleaved.append(UInt8(ascii: "}") ^ mask[0])
        assertClosesWith1002(sending: interleaved, label: "Interleaved data opcode")
    }

    @MainActor
    func testOfflineLocalWebTerminalAssetsServingGzipPlainETagTraversalAndBilingualRender() throws {
        // 1. Verify every bundled asset decompresses cleanly and matches its exact sha384 SRI digest
        for (name, desc) in FeishuWebTerminalAssets.descriptors {
            let gz = try XCTUnwrap(FeishuWebTerminalAssets.asset(named: name, preferGzip: true))
            XCTAssertTrue(gz.isGzipped)
            let plain = try XCTUnwrap(FeishuWebTerminalAssets.asset(named: name, preferGzip: false))
            XCTAssertFalse(plain.isGzipped)
            let digest = "sha384-" + Data(SHA384.hash(data: plain.body)).base64EncodedString()
            XCTAssertEqual(digest, desc.integrity, "Bundled asset \(name) must match verified SRI digest")
        }

        // 2. Verify bilingual rendering switches <html lang> and __I18N__ cleanly
        let enHTML = FeishuWebTerminalHTMLTemplate.render(
            title: "Demo",
            hasToken: true,
            assetBase: "/t/tun1/_assets",
            usesChinese: false
        )
        XCTAssertTrue(enHTML.contains(#"<html lang="en">"#))
        XCTAssertTrue(enHTML.contains(#"href="/t/tun1/_assets/xterm.min.css""#))
        XCTAssertTrue(enHTML.contains("Read-only mode · No write permission"))

        let zhHTML = FeishuWebTerminalHTMLTemplate.render(
            title: "Demo",
            hasToken: true,
            assetBase: "/_assets",
            usesChinese: true
        )
        XCTAssertTrue(zhHTML.contains(#"<html lang="zh-CN">"#))
        XCTAssertTrue(zhHTML.contains("只读模式 · 无写入权限"))

        // 3. Verify live HTTP serving: gzip, plain, relay prefix, 304 ETag, path traversal 404, no-CDN CSP
        _ = NSApplication.shared
        let originalShell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        let suite = TestDefaults.name("FugueWTAssets-" + UUID().uuidString)
        let defaults = TestDefaults.suite(suite)!
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        defer {
            model.closeAll()
            if let originalShell { setenv("SHELL", originalShell, 1) } else { unsetenv("SHELL") }
            defaults.removeTestSuite(named: suite)
        }

        let paneID = model.tabs[0].focused
        let server = FeishuWebTerminalServer { [weak model] id in
            guard let model, !model.isClosed, let found = model.panes[id], !found.isClosed else { return nil }
            return (pane: found, title: "Assets")
        }
        try server.start(bindAddress: "127.0.0.1")
        defer { server.stop() }
        let serverPort = server.port
        let link = try XCTUnwrap(server.issueLink(paneID: paneID, writable: true))
        let parsed = try XCTUnwrap(URLComponents(string: link.url))
        let query = parsed.percentEncodedQuery ?? ""

        func runRaw(_ req: String) -> Data {
            let done = DispatchSemaphore(value: 0)
            let box = AtomicBox(Data())
            DispatchQueue.global().async {
                defer { done.signal() }
                let fd = Self.connect(serverPort)
                guard fd >= 0 else { return }
                defer { Darwin.close(fd) }
                let bytes = Array(req.utf8)
                _ = Darwin.write(fd, bytes, bytes.count)
                var out = Data()
                var buf = [UInt8](repeating: 0, count: 16_384)
                while true {
                    let n = Darwin.read(fd, &buf, buf.count)
                    if n <= 0 { break }
                    out.append(contentsOf: buf.prefix(n))
                }
                box.value = out
            }
            while done.wait(timeout: .now()) == .timedOut {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            return box.value
        }

        // Gzip asset request
        let gzRaw = runRaw("GET /_assets/xterm.min.css HTTP/1.1\r\nHost: 127.0.0.1:\(serverPort)\r\nAccept-Encoding: gzip, deflate\r\n\r\n")
        let sep = Data("\r\n\r\n".utf8)
        let gzSep = try XCTUnwrap(gzRaw.range(of: sep))
        let gzHead = try XCTUnwrap(String(data: gzRaw[..<gzSep.lowerBound], encoding: .utf8))
        XCTAssertTrue(gzHead.hasPrefix("HTTP/1.1 200 OK"))
        XCTAssertTrue(gzHead.contains("Content-Encoding: gzip"))
        XCTAssertTrue(gzHead.contains("Cache-Control: public, max-age=31536000, immutable"))

        // Plain asset request through relay prefix `/t/tun1/_assets/xterm.min.css`
        let plainRaw = runRaw("GET /t/tun1/_assets/xterm.min.css HTTP/1.1\r\nHost: 127.0.0.1:\(serverPort)\r\n\r\n")
        let plainSep = try XCTUnwrap(plainRaw.range(of: sep))
        let plainHead = try XCTUnwrap(String(data: plainRaw[..<plainSep.lowerBound], encoding: .utf8))
        let plainBody = Data(plainRaw[plainSep.upperBound...])
        XCTAssertTrue(plainHead.hasPrefix("HTTP/1.1 200 OK"))
        XCTAssertFalse(plainHead.contains("Content-Encoding: gzip"))
        XCTAssertEqual(
            "sha384-" + Data(SHA384.hash(data: plainBody)).base64EncodedString(),
            FeishuWebTerminalAssets.descriptors["xterm.min.css"]?.integrity
        )

        // 304 Not Modified via ETag
        let etag = try XCTUnwrap(FeishuWebTerminalAssets.descriptors["xterm.min.css"]?.etag)
        let notModRaw = runRaw("GET /_assets/xterm.min.css HTTP/1.1\r\nHost: 127.0.0.1:\(serverPort)\r\nIf-None-Match: \(etag)\r\n\r\n")
        let notModHead = try XCTUnwrap(String(data: notModRaw, encoding: .utf8))
        XCTAssertTrue(notModHead.hasPrefix("HTTP/1.1 304 Not Modified"))

        // Traversal / unknown asset returns 404
        let travRaw = runRaw("GET /_assets/..%2F..%2Fetc%2Fpasswd HTTP/1.1\r\nHost: 127.0.0.1:\(serverPort)\r\n\r\n")
        let travHead = try XCTUnwrap(String(data: travRaw, encoding: .utf8))
        XCTAssertTrue(travHead.hasPrefix("HTTP/1.1 404 Not Found"))

        // HTML page behind relay prefix emits `/t/tun1/_assets/...` and strict no-CDN CSP
        let pageRaw = runRaw("GET /t/tun1/s/\(paneID.uuidString.lowercased())?\(query) HTTP/1.1\r\nHost: 127.0.0.1:\(serverPort)\r\n\r\n")
        let pageText = try XCTUnwrap(String(data: pageRaw, encoding: .utf8))
        XCTAssertTrue(pageText.hasPrefix("HTTP/1.1 200 OK"))
        XCTAssertFalse(pageText.contains("cdn.jsdelivr.net"), "HTML and CSP must not reference cdn.jsdelivr.net")
        XCTAssertTrue(pageText.contains(#"src="/t/tun1/_assets/xterm.min.js""#))
    }

    // MARK: - Flicker & Exact Browser Width Regression Tests

    func testLiveStreamRelayOwnerModeSuppressesResizeEchoHandlesOwnershipToggleAndCoalescesSync2026() {
        // 1. Owner mode (`pinFixedGrid: false`) must NOT echo out-of-band grid_pin back to client,
        //    and dynamic ownership toggles must emit exact out-of-band control envelopes in stream order.
        do {
            let framesBox = AtomicBox<[FeishuWebTerminalServer.LiveStreamFrame]>([])
            let doneSem = DispatchSemaphore(value: 0)
            let relay = FeishuWebTerminalServer.LiveStreamRelay(
                coalesceWindow: 0.015,
                coalesceMaxBytes: 64 * 1024,
                sendFrame: { frame in
                    framesBox.value.append(frame)
                    if case .ptyOutput(let data) = frame,
                       String(decoding: data, as: UTF8.self).contains("DONE_OWNER") {
                        doneSem.signal()
                    }
                    return true
                }
            )
            defer { relay.stop() }
            XCTAssertTrue(relay.flushAndBeginLiveStreaming(pinFixedGrid: false))

            // Resize while client is owner -> suppressed (no self-lock!)
            relay.enqueueResize(cols: 132, rows: 42)
            relay.enqueueOutput(Data("owner-out".utf8))
            usleep(30_000)
            XCTAssertEqual(framesBox.value, [.ptyOutput(Data("owner-out".utf8))], "Owner mode must never echo grid_pin back to browser")

            // Desktop takes over -> emits out-of-band grid_pin and forwards subsequent desktop resizes
            relay.enqueueOwnershipChange(pinFixedGrid: true, cols: 110, rows: 34)
            relay.enqueueResize(cols: 112, rows: 35)
            usleep(30_000)
            XCTAssertEqual(framesBox.value, [
                .ptyOutput(Data("owner-out".utf8)),
                .control(FeishuWebTerminalServer.ControlMessage.gridPin(cols: 110, rows: 34).jsonText),
                .control(FeishuWebTerminalServer.ControlMessage.gridPin(cols: 112, rows: 35).jsonText)
            ])

            // Desktop yields back to browser -> emits grid_owner and suppresses browser resizes again
            relay.enqueueOwnershipChange(pinFixedGrid: false, cols: 112, rows: 35)
            relay.enqueueResize(cols: 148, rows: 46)
            relay.enqueueOutput(Data("DONE_OWNER".utf8))
            XCTAssertEqual(doneSem.wait(timeout: .now() + 1.0), .success)
            XCTAssertEqual(framesBox.value, [
                .ptyOutput(Data("owner-out".utf8)),
                .control(FeishuWebTerminalServer.ControlMessage.gridPin(cols: 110, rows: 34).jsonText),
                .control(FeishuWebTerminalServer.ControlMessage.gridPin(cols: 112, rows: 35).jsonText),
                .control(FeishuWebTerminalServer.ControlMessage.gridOwner.jsonText),
                .ptyOutput(Data("DONE_OWNER".utf8))
            ])
        }

        // 2. Unclosed DEC Mode 2026 (`\x1b[?2026h` without `\x1b[?2026l`), including sequences split across
        //    chunk boundaries (`\x1b[?20` + `26h` and `\x1b[?202` + `6l`), holds leading-edge dispatch so
        //    TUI clear+repaint frames coalesce into a single binary WebSocket frame.
        do {
            let framesBox = AtomicBox<[FeishuWebTerminalServer.LiveStreamFrame]>([])
            let leadingSent = DispatchSemaphore(value: 0)
            let syncSent = DispatchSemaphore(value: 0)
            let splitSyncSent = DispatchSemaphore(value: 0)
            let relay = FeishuWebTerminalServer.LiveStreamRelay(
                coalesceWindow: 0.030,
                coalesceMaxBytes: 64 * 1024,
                sendFrame: { frame in
                    framesBox.value.append(frame)
                    if framesBox.value.count == 1 { leadingSent.signal() }
                    if case .ptyOutput(let data) = frame {
                        let text = String(decoding: data, as: UTF8.self)
                        if text.contains("END_SYNC") { syncSent.signal() }
                        if text.contains("SPLIT_END") { splitSyncSent.signal() }
                    }
                    return true
                }
            )
            defer { relay.stop() }
            XCTAssertTrue(relay.flushAndBeginLiveStreaming(pinFixedGrid: false))

            // Normal output still flushes immediately on leading edge
            let t0 = ProcessInfo.processInfo.systemUptime
            relay.enqueueOutput(Data("A".utf8))
            XCTAssertEqual(leadingSent.wait(timeout: .now() + 0.5), .success)
            XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - t0, 0.025)

            // Wait past coalesceWindow so next chunk WOULD normally take the leading-edge path
            usleep(40_000)

            // Unclosed BSU chunk must wait for ESU within coalesceWindow instead of flushing half-cleared frame
            relay.enqueueOutput(Data("\u{1B}[?2026h\u{1B}[2J\u{1B}[Hpart1-".utf8))
            usleep(8_000)
            XCTAssertEqual(framesBox.value, [.ptyOutput(Data("A".utf8))], "Unclosed DEC 2026 sync frame must wait instead of flashing a cleared screen")

            relay.enqueueOutput(Data("part2-END_SYNC\u{1B}[?2026l".utf8))
            XCTAssertEqual(syncSent.wait(timeout: .now() + 1.0), .success)
            XCTAssertEqual(framesBox.value, [
                .ptyOutput(Data("A".utf8)),
                .ptyOutput(Data("\u{1B}[?2026h\u{1B}[2J\u{1B}[Hpart1-part2-END_SYNC\u{1B}[?2026l".utf8))
            ])

            // Split BSU/ESU across chunk boundaries (incremental DFA state machine)
            usleep(40_000)
            relay.enqueueOutput(Data("\u{1B}[?20".utf8))
            relay.enqueueOutput(Data("26hsplit-body-\u{1B}[?202".utf8))
            usleep(8_000)
            XCTAssertEqual(framesBox.value.count, 2, "Split BSU/ESU must remain held in sync state until ESU completes")
            relay.enqueueOutput(Data("6lSPLIT_END".utf8))
            XCTAssertEqual(splitSyncSent.wait(timeout: .now() + 1.0), .success)
            XCTAssertEqual(framesBox.value.last, .ptyOutput(Data("\u{1B}[?2026hsplit-body-\u{1B}[?2026lSPLIT_END".utf8)))
        }
    }

    func testWebTerminalSync2026BufferingAndExactFitDimensions() throws {
        let html = FeishuWebTerminalHTMLTemplate.render(
            title: "SyncFitTest",
            hasToken: true,
            wsQueryOverride: "?token=tok123"
        )
        let sessionJS = try extractUnifiedSessionJS(from: html)

        // 1. Verify DEC Mode 2026 buffering + rAF coalescing + split escape boundaries + safety timeouts
        do {
            let ctx = try XCTUnwrap(JSContext())
            ctx.exceptionHandler = { _, exc in
                XCTFail("JS exception in sync test: \(exc?.toString() ?? "unknown")")
            }
            ctx.evaluateScript("""
                var window = { devicePixelRatio: 1, innerWidth: 1000 };
                var document = { visibilityState: 'visible' };
                function _wbLogError() {}
                function TextDecoder() {
                  this.decode = function(bytes) {
                    var out = '';
                    for (var i = 0; i < bytes.length; i++) out += String.fromCharCode(bytes[i]);
                    return out;
                  };
                }
                var _writes = [];
                var _nextTimerId = 1, _timers = {};
                function setTimeout(fn, delay) {
                  var id = _nextTimerId++;
                  _timers[id] = { id: id, fn: fn, delay: delay };
                  return id;
                }
                function clearTimeout(id) { delete _timers[id]; }
                function fireTimer(id) {
                  var t = _timers[id];
                  if (!t) return false;
                  delete _timers[id];
                  t.fn();
                  return true;
                }
                var _nextRafId = 1, _rafs = {};
                function requestAnimationFrame(fn) {
                  var id = _nextRafId++;
                  _rafs[id] = fn;
                  return id;
                }
                function cancelAnimationFrame(id) { delete _rafs[id]; }
                function flushRaf() {
                  var ids = Object.keys(_rafs);
                  for (var i = 0; i < ids.length; i++) {
                    var fn = _rafs[ids[i]];
                    delete _rafs[ids[i]];
                    fn();
                  }
                }
                function Terminal(opts) {
                  this.options = opts || {};
                  this.cols = 80;
                  this.rows = 24;
                  this.onData = function() {};
                  this.loadAddon = function() {};
                  this.scrollToBottom = function() {};
                  this.write = function(data, cb) { _writes.push(data); if (cb) cb(); };
                }
            """)
            ctx.evaluateScript(sessionJS)
            ctx.evaluateScript("var sess = new FugueTerminalSession({ isPrimary: true, hasToken: true });")

            // Multiple normal chunks within one vsync coalesce into ONE term.write()
            ctx.evaluateScript("sess.feedSyncOutput('hello '); sess.feedSyncOutput('world');")
            XCTAssertEqual(ctx.evaluateScript("_writes.length").toInt32(), 0, "Visible tab should batch writes to next animation frame")
            ctx.evaluateScript("flushRaf();")
            XCTAssertEqual(ctx.evaluateScript("_writes.length").toInt32(), 1)
            XCTAssertEqual(ctx.evaluateScript("_writes[0]").toString(), "hello world")

            // Split BSU (`\x1b[?20` + `26h`) and split ESU (`\x1b[?202` + `6l`) across 4 chunks:
            // pre-text flushes on rAF, sync body stays buffered until full ESU arrives, then emits atomically.
            ctx.evaluateScript("""
                _writes = [];
                sess.feedSyncOutput('pre\\x1b[?20');
                flushRaf();
            """)
            XCTAssertEqual(ctx.evaluateScript("_writes.length").toInt32(), 1)
            XCTAssertEqual(ctx.evaluateScript("_writes[0]").toString(), "pre")

            ctx.evaluateScript("""
                sess.feedSyncOutput('26h\\x1b[2J\\x1b[Hline1\\n');
                sess.feedSyncOutput('line2\\x1b[?202');
                flushRaf();
            """)
            // Still inside sync update -> MUST NOT paint half-cleared frame yet!
            XCTAssertEqual(ctx.evaluateScript("_writes.length").toInt32(), 1, "Mid-sync redraw must stay buffered until ESU")
            XCTAssertTrue(ctx.evaluateScript("sess.syncActive").toBool())

            ctx.evaluateScript("""
                sess.feedSyncOutput('6lpost');
                flushRaf();
            """)
            XCTAssertFalse(ctx.evaluateScript("sess.syncActive").toBool())
            XCTAssertEqual(ctx.evaluateScript("_writes.length").toInt32(), 2)
            XCTAssertEqual(ctx.evaluateScript("_writes[1]").toString(), "\u{1B}[2J\u{1B}[Hline1\nline2post")

            // Safety timeout (120ms) flushes an unclosed sync frame including any partial tail
            ctx.evaluateScript("""
                _writes = [];
                sess.feedSyncOutput('\\x1b[?2026hstuck-frame\\x1b[');
                flushRaf();
            """)
            XCTAssertEqual(ctx.evaluateScript("_writes.length").toInt32(), 0)
            XCTAssertTrue(ctx.evaluateScript("fireTimer(sess.syncTimer)").toBool())
            ctx.evaluateScript("flushRaf();")
            XCTAssertFalse(ctx.evaluateScript("sess.syncActive").toBool())
            XCTAssertEqual(ctx.evaluateScript("_writes.length").toInt32(), 1)
            XCTAssertEqual(ctx.evaluateScript("_writes[0]").toString(), "stuck-frame\u{1B}[")

            // Standalone trailing ESC flushes after 16ms tail timer so it is never stranded
            ctx.evaluateScript("""
                _writes = [];
                sess.feedSyncOutput('ok\\x1b');
                flushRaf();
            """)
            XCTAssertEqual(ctx.evaluateScript("_writes[0]").toString(), "ok")
            XCTAssertTrue(ctx.evaluateScript("fireTimer(sess.syncTailTimer)").toBool())
            ctx.evaluateScript("flushRaf();")
            XCTAssertEqual(ctx.evaluateScript("_writes[1]").toString(), "\u{1B}")

            // Reset discards buffered sync & rAF data cleanly
            ctx.evaluateScript("""
                _writes = [];
                sess.feedSyncOutput('\\x1b[?2026hpending');
                sess.resetSyncOutput();
                flushRaf();
            """)
            XCTAssertFalse(ctx.evaluateScript("sess.syncActive").toBool())
            XCTAssertEqual(ctx.evaluateScript("_writes.length").toInt32(), 0)
        }

        // 2. Verify FugueTerminalSession.fitTerminal exact width math + real scrollbar measurement + zero _renderService.clear()
        do {
            let ctx = try XCTUnwrap(JSContext())
            ctx.exceptionHandler = { _, exc in
                XCTFail("JS exception in fit test: \(exc?.toString() ?? "unknown")")
            }
            ctx.evaluateScript("""
                var _rect = { width: 1000.6, height: 600.4 };
                var _vp = { offsetWidth: 1000, clientWidth: 1000 }; // overlay scrollbar: 0px
                var _pad = { paddingLeft: '10px', paddingRight: '10px', paddingTop: '6px', paddingBottom: '6px' };
                var _cell = { width: 8.0, height: 16.0 };
                var _clearCalls = 0, _resizeCalls = [], _fitFallbackCalls = 0;
                var document = { visibilityState: 'visible' };
                var window = { devicePixelRatio: 1, innerWidth: 1000, getComputedStyle: function() { return _pad; } };
                function _wbLogError() {}
                function TextDecoder() { this.decode = function() { return ''; }; }
                var _host = {
                  getBoundingClientRect: function() { return _rect; },
                  clientWidth: 1000,
                  clientHeight: 600,
                  classList: { toggle: function() {} }
                };
                function Terminal(opts) {
                  this.cols = 80;
                  this.rows = 24;
                  this.options = Object.assign({ scrollback: 10000 }, opts || {});
                  this.element = { querySelector: function() { return _vp; } };
                  this._core = {
                    _renderService: {
                      dimensions: { css: { cell: _cell } },
                      clear: function() { _clearCalls++; }
                    }
                  };
                  this.onData = function() {};
                  this.loadAddon = function() {};
                  this.resize = function(c, r) { this.cols = c; this.rows = r; _resizeCalls.push(c + 'x' + r); };
                }
            """)
            ctx.evaluateScript(sessionJS)
            ctx.evaluateScript("""
                var sess = new FugueTerminalSession({ hostEl: _host, isPrimary: true, hasToken: true });
                sess.fitAddon = { fit: function() { _fitFallbackCalls++; } };
            """)

            // Overlay scrollbar (0px): availW = 1000.6 - 20 = 980.6 -> 122 cols; availH = 600.4 - 12 = 588.4 -> 36 rows
            ctx.evaluateScript("sess.fitTerminal();")
            XCTAssertEqual(ctx.evaluateScript("sess.term.cols").toInt32(), 122)
            XCTAssertEqual(ctx.evaluateScript("sess.term.rows").toInt32(), 36)
            XCTAssertEqual(ctx.evaluateScript("_clearCalls").toInt32(), 0, "fitTerminal must never blank via _renderService.clear()")
            XCTAssertEqual(ctx.evaluateScript("_fitFallbackCalls").toInt32(), 0)
            XCTAssertEqual(ctx.evaluateScript("_resizeCalls.length").toInt32(), 1)

            // Repeated call with identical dimensions performs 0 term.resize() calls
            ctx.evaluateScript("sess.fitTerminal();")
            XCTAssertEqual(ctx.evaluateScript("_resizeCalls.length").toInt32(), 1)

            // Classic 8px scrollbar: availW = 1000.6 - 20 - 8 = 972.6 -> 121 cols (NOT FitAddon's phantom 14-15px!)
            ctx.evaluateScript("_vp.clientWidth = 992; sess.fitTerminal();")
            XCTAssertEqual(ctx.evaluateScript("sess.term.cols").toInt32(), 121)
            XCTAssertEqual(ctx.evaluateScript("sess.term.rows").toInt32(), 36)
            XCTAssertEqual(ctx.evaluateScript("_clearCalls").toInt32(), 0)

            // Fixed-grid mode leaves remote dimensions untouched
            ctx.evaluateScript("sess.fixedSize = true; _rect.width = 500; sess.fitTerminal();")
            XCTAssertEqual(ctx.evaluateScript("sess.term.cols").toInt32(), 121)
        }
    }

    @MainActor
    func testWebTerminalOwnerModeLiveResizeDoesNotSelfLockIntoFixedGrid() throws {
        _ = NSApplication.shared
        let originalShell = ProcessInfo.processInfo.environment["SHELL"]
        let originalActiveProvider = TerminalPane.isDesktopApplicationActive
        setenv("SHELL", "/bin/sh", 1)
        TerminalPane.isDesktopApplicationActive = { false }
        let suite = TestDefaults.name("FugueWTOwnerResize-" + UUID().uuidString)
        let defaults = TestDefaults.suite(suite)!
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        defer {
            TerminalPane.isDesktopApplicationActive = originalActiveProvider
            model.closeAll()
            if let originalShell { setenv("SHELL", originalShell, 1) } else { unsetenv("SHELL") }
            defaults.removeTestSuite(named: suite)
        }

        let paneID = model.tabs[0].focused
        let pane = try XCTUnwrap(model.panes[paneID])
        let server = FeishuWebTerminalServer { [weak model] id in
            guard let model, !model.isClosed, let found = model.panes[id], !found.isClosed else { return nil }
            return (pane: found, title: "OwnerResize")
        }
        try server.start(bindAddress: "127.0.0.1")
        defer { server.stop() }

        let link = try XCTUnwrap(server.issueLink(paneID: paneID, writable: true))
        let parsed = try XCTUnwrap(URLComponents(string: link.url))
        let wsPath = parsed.path + "/?" + (parsed.percentEncodedQuery ?? "")
        let serverPort = server.port

        let clientBox = AtomicBox<(fd: Int32, trailing: Data)?>(nil)
        let connectedSem = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            clientBox.value = Self.openWebSocket(port: serverPort, path: wsPath)
            connectedSem.signal()
        }
        while connectedSem.wait(timeout: .now()) == .timedOut {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        let client = try XCTUnwrap(clientBox.value)
        defer { Darwin.close(client.fd) }

        let expectedOwnerControl = FeishuWebTerminalServer.ControlMessage.gridOwner.jsonText
        let expectedEchoControl = FeishuWebTerminalServer.ControlMessage.gridPin(cols: 138, rows: 42).jsonText
        let framesBox = AtomicBox<[String]>([])
        let ownerFrameSeen = AtomicBox<Bool>(false)
        let readerDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer { readerDone.signal() }
            var buf = client.trailing
            while let (op, payload) = Self.readNextWSFrame(fd: client.fd, buffer: &buf) {
                if op == 0x1, let text = String(data: payload, encoding: .utf8) {
                    framesBox.value.append(text)
                    if text == expectedOwnerControl {
                        ownerFrameSeen.value = true
                    }
                } else if op == 0x8 {
                    break
                }
            }
        }

        XCTAssertTrue(pollUntil(timeout: 2.0) { ownerFrameSeen.value }, "Writable client on inactive desktop pane must receive out-of-band grid_owner control")

        // Send browser resize frame and confirm PTY resizes cleanly WITHOUT echoing grid_pin(138, 42) back
        let resizeJSON = Data(#"{"type":"resize","cols":138,"rows":42}"#.utf8)
        Self.sendMaskedWSFrame(fd: client.fd, opcode: 0x1, payload: resizeJSON)

        XCTAssertTrue(pollUntil(timeout: 2.0) { pane.size.columns == 138 && pane.size.rows == 42 }, "Owner browser resize must update pane columns/rows")
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))

        let echoedFixedGrid = framesBox.value.contains { $0 == expectedEchoControl }
        XCTAssertFalse(echoedFixedGrid, "Server must NOT echo grid_pin(138, 42) back to owner browser")

        Darwin.shutdown(client.fd, SHUT_RDWR)
        while readerDone.wait(timeout: .now()) == .timedOut {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    @MainActor
    func testLastActiveWriterOwnershipIdleGraceManualToggleAndMultiClientHandoff() throws {
        _ = NSApplication.shared
        let originalShell = ProcessInfo.processInfo.environment["SHELL"]
        let originalActive = TerminalPane.isDesktopApplicationActive
        let originalClock = TerminalPane.desktopOwnershipClock
        let originalGrace = TerminalPane.desktopActiveIdleGrace
        setenv("SHELL", "/bin/sh", 1)
        var fakeNow: TimeInterval = 100.0
        TerminalPane.isDesktopApplicationActive = { false }
        TerminalPane.desktopOwnershipClock = { fakeNow }
        TerminalPane.desktopActiveIdleGrace = 30.0
        let suite = TestDefaults.name("FugueWTLastWriter-" + UUID().uuidString)
        let defaults = TestDefaults.suite(suite)!
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        defer {
            TerminalPane.isDesktopApplicationActive = originalActive
            TerminalPane.desktopOwnershipClock = originalClock
            TerminalPane.desktopActiveIdleGrace = originalGrace
            model.closeAll()
            if let originalShell { setenv("SHELL", originalShell, 1) } else { unsetenv("SHELL") }
            defaults.removeTestSuite(named: suite)
        }

        let paneID = model.tabs[0].focused
        let pane = try XCTUnwrap(model.panes[paneID])
        pane.recordDesktopSize(columns: 104, rows: 32, cellWidth: 16, cellHeight: 32)

        // 1. Direct state-machine test: desktop interaction + 30s idle grace + manual follow + explicit reclaim
        let connA = "conn-a"
        let connB = "conn-b"
        var observedEvents: [(TerminalPane.GridOwner, UInt16, UInt16)] = []
        pane.addGridOwnershipObserver(for: connA) { owner, c, r in
            observedEvents.append((owner, c, r))
        }
        // Desktop inactive -> connecting writable client A automatically owns grid
        XCTAssertEqual(pane.registerWritableWebClientOnConnect(connectionID: connA), .web(connA))
        XCTAssertTrue(pane.canWebClientResize(connA))
        XCTAssertFalse(pane.canWebClientResize(connB))

        // Desktop user types/clicks -> immediately reclaims .desktop and restores lastDesktopSize (104x32)
        pane.resize(columns: 150, rows: 44, cellWidth: 16, cellHeight: 32)
        pane.markDesktopInteraction()
        XCTAssertEqual(pane.gridOwner, .desktop)
        XCTAssertEqual(pane.size.columns, 104)
        XCTAssertEqual(pane.size.rows, 32)
        XCTAssertEqual(observedEvents.last?.0, .desktop)

        // Web client A types -> Last-Active-Writer Wins promotes connA immediately!
        pane.claimWebGridOwnership(connectionID: connA, explicit: false)
        XCTAssertEqual(pane.gridOwner, .web(connA))

        // Web client A clicks "Follow Desktop" -> yields ownership, restores 104x32, and pins follow mode
        pane.resize(columns: 140, rows: 40, cellWidth: 16, cellHeight: 32)
        pane.yieldWebGridOwnership(connectionID: connA, explicitFollow: true)
        XCTAssertEqual(pane.gridOwner, .desktop)
        XCTAssertEqual(pane.size.columns, 104)
        XCTAssertEqual(pane.size.rows, 32)

        // Typing while manually pinned to Follow Desktop must respect user's manual toggle
        pane.claimWebGridOwnership(connectionID: connA, explicit: false)
        XCTAssertEqual(pane.gridOwner, .desktop)

        // Clicking "Auto-fit" (explicit: true) immediately reclaims ownership!
        pane.claimWebGridOwnership(connectionID: connA, explicit: true)
        XCTAssertEqual(pane.gridOwner, .web(connA))

        // Clean up unit observer before live socket test
        pane.removeGridOwnershipObserver(for: connA)
        XCTAssertEqual(pane.gridOwner, .desktop)

        // 2. End-to-end live WebSocket test: manual grid_mode toggle + Last-Active-Writer across 2 clients
        let server = FeishuWebTerminalServer { [weak model] id in
            guard let model, !model.isClosed, let found = model.panes[id], !found.isClosed else { return nil }
            return (pane: found, title: "LastWriterWS")
        }
        try server.start(bindAddress: "127.0.0.1")
        defer { server.stop() }
        let serverPort = server.port
        let link = try XCTUnwrap(server.issueLink(paneID: paneID, writable: true))
        let parsed = try XCTUnwrap(URLComponents(string: link.url))
        let wsPath = parsed.path + "/?" + (parsed.percentEncodedQuery ?? "")

        func openClient() throws -> (fd: Int32, trailing: Data) {
            let box = AtomicBox<(fd: Int32, trailing: Data)?>(nil)
            let sem = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                box.value = Self.openWebSocket(port: serverPort, path: wsPath)
                sem.signal()
            }
            while sem.wait(timeout: .now()) == .timedOut {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            return try XCTUnwrap(box.value)
        }

        let client1 = try openClient()
        defer { Darwin.close(client1.fd) }
        let c1Frames = AtomicBox<[String]>([])
        let c1Done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer { c1Done.signal() }
            var buf = client1.trailing
            while let (op, payload) = Self.readNextWSFrame(fd: client1.fd, buffer: &buf) {
                if op == 0x1, let text = String(data: payload, encoding: .utf8) {
                    c1Frames.value.append(text)
                } else if op == 0x8 { break }
            }
        }

        let ownerCtrl = FeishuWebTerminalServer.ControlMessage.gridOwner.jsonText
        let pin104Ctrl = FeishuWebTerminalServer.ControlMessage.gridPin(cols: 104, rows: 32).jsonText
        let pin150Ctrl = FeishuWebTerminalServer.ControlMessage.gridPin(cols: 150, rows: 44).jsonText

        XCTAssertTrue(pollUntil(timeout: 2.0) { c1Frames.value.contains(ownerCtrl) })

        // Client 1 resizes to 140x40
        Self.sendMaskedWSFrame(fd: client1.fd, opcode: 0x1, payload: Data(#"{"type":"resize","cols":140,"rows":40}"#.utf8))
        XCTAssertTrue(pollUntil(timeout: 2.0) { pane.size.columns == 140 && pane.size.rows == 40 })

        // Client 1 switches to manual "follow" -> restores desktop 104x32 and receives grid_pin(104, 32)
        Self.sendMaskedWSFrame(fd: client1.fd, opcode: 0x1, payload: Data(#"{"type":"grid_mode","mode":"follow"}"#.utf8))
        XCTAssertTrue(pollUntil(timeout: 2.0) {
            pane.size.columns == 104 && pane.size.rows == 32 &&
            c1Frames.value.contains(pin104Ctrl)
        })

        // While in follow mode, resize from client 1 is ignored
        Self.sendMaskedWSFrame(fd: client1.fd, opcode: 0x1, payload: Data(#"{"type":"resize","cols":160,"rows":50}"#.utf8))
        RunLoop.main.run(until: Date().addingTimeInterval(0.12))
        XCTAssertEqual(pane.size.columns, 104)

        // Client 1 clicks "owner" -> regains ownership and resize to 150x44 succeeds
        let ownerCountBefore = c1Frames.value.filter { $0 == ownerCtrl }.count
        Self.sendMaskedWSFrame(fd: client1.fd, opcode: 0x1, payload: Data(#"{"type":"grid_mode","mode":"owner"}"#.utf8))
        XCTAssertTrue(pollUntil(timeout: 2.0) {
            c1Frames.value.filter { $0 == ownerCtrl }.count > ownerCountBefore
        })
        Self.sendMaskedWSFrame(fd: client1.fd, opcode: 0x1, payload: Data(#"{"type":"resize","cols":150,"rows":44}"#.utf8))
        XCTAssertTrue(pollUntil(timeout: 2.0) { pane.size.columns == 150 && pane.size.rows == 44 })

        // Client 2 connects and sends input -> Last-Active-Writer Wins hands ownership to Client 2 and pins Client 1!
        let client2 = try openClient()
        defer { Darwin.close(client2.fd) }
        let c2Frames = AtomicBox<[String]>([])
        let c2Done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer { c2Done.signal() }
            var buf = client2.trailing
            while let (op, payload) = Self.readNextWSFrame(fd: client2.fd, buffer: &buf) {
                if op == 0x1, let text = String(data: payload, encoding: .utf8) {
                    c2Frames.value.append(text)
                } else if op == 0x8 { break }
            }
        }
        XCTAssertTrue(pollUntil(timeout: 2.0) { c2Frames.value.contains(ownerCtrl) })
        XCTAssertTrue(pollUntil(timeout: 2.0) { c1Frames.value.contains(pin150Ctrl) })

        // Client 1 sends input -> Last-Active-Writer Wins promotes Client 1 back to owner!
        let c1OwnersBeforeInput = c1Frames.value.filter { $0 == ownerCtrl }.count
        Self.sendMaskedWSFrame(fd: client1.fd, opcode: 0x1, payload: Data(#"{"type":"input","data":"a"}"#.utf8))
        XCTAssertTrue(pollUntil(timeout: 2.0) {
            c1Frames.value.filter { $0 == ownerCtrl }.count > c1OwnersBeforeInput
        })

        fakeNow += 40.0
        Darwin.shutdown(client1.fd, SHUT_RDWR)
        Darwin.shutdown(client2.fd, SHUT_RDWR)
        while c1Done.wait(timeout: .now()) == .timedOut {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        while c2Done.wait(timeout: .now()) == .timedOut {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    func testWebTerminalHidesTrafficBytesIncludesGridModeToggleAndDesktopCollapsibleSidebar() {
        let zhHTML = FeishuWebTerminalHTMLTemplate.render(
            title: "HUDTest",
            hasToken: true,
            navToken: "nav_tok",
            usesChinese: true
        )
        XCTAssertFalse(zhHTML.contains("id=\"status-bytes\""), "Traffic bytes element must be removed")
        XCTAssertFalse(zhHTML.contains("已接收 "), "Traffic bytes prefix must no longer appear")
        XCTAssertTrue(zhHTML.contains("id=\"hud-bar\""))
        XCTAssertTrue(zhHTML.contains("id=\"grid-mode-btn\""))
        XCTAssertTrue(zhHTML.contains("自适应"))
        XCTAssertTrue(zhHTML.contains("跟随桌面"))
        XCTAssertTrue(zhHTML.contains("id=\"workspace-shell\""))
        XCTAssertTrue(zhHTML.contains("id=\"nav-sidebar-toggle\""))
        XCTAssertTrue(zhHTML.contains("id=\"nav-resizer\""))
        XCTAssertTrue(zhHTML.contains("body.nav.desktop-workspace.sidebar-open #nav-sheet"))
        XCTAssertTrue(zhHTML.contains("fugue.wt.sidebarOpen"))
        XCTAssertTrue(zhHTML.contains("fugue.wt.collapsedSessions"))
        XCTAssertTrue(zhHTML.contains("#status{display:inline-flex;align-items:center;justify-content:center;height:22px"))
        XCTAssertTrue(zhHTML.contains("id=\"pane-stage\""))
        XCTAssertTrue(zhHTML.contains("id=\"primary-pane-header\""))
        XCTAssertTrue(zhHTML.contains("createSplitPaneInstance"))
        XCTAssertTrue(zhHTML.contains("向右分屏 (⌘D)"))
        XCTAssertTrue(zhHTML.contains("向下分屏 (⌘⇧D)"))

        let enHTML = FeishuWebTerminalHTMLTemplate.render(
            title: "HUDTestEN",
            hasToken: true,
            navToken: "nav_tok",
            usesChinese: false
        )
        XCTAssertFalse(enHTML.contains("Received "))
        XCTAssertTrue(enHTML.contains("Auto-fit"))
        XCTAssertTrue(enHTML.contains("Hide Sidebar (⌘/)"))
        XCTAssertTrue(enHTML.contains("Split Right (⌘D)"))
    }

    @MainActor
    func testGlobalWebGridModePersistsAcrossTabsAndConnections() throws {
        let suiteName = TestDefaults.name("fugue-global-grid-mode-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suiteName))
        defer { UserDefaults.standard.removeTestSuite(named: suiteName) }

        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let idleCmd = TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"])
        let pane1 = try XCTUnwrap(model.newTab(cwd: "/tmp", command: idleCmd))
        let pane2 = try XCTUnwrap(model.newTab(cwd: "/tmp", command: idleCmd))
        pane1.resize(columns: 100, rows: 30)
        pane2.resize(columns: 100, rows: 30)

        let origActive = TerminalPane.isDesktopApplicationActive
        let origClock = TerminalPane.desktopOwnershipClock
        defer {
            TerminalPane.isDesktopApplicationActive = origActive
            TerminalPane.desktopOwnershipClock = origClock
        }

        var now: TimeInterval = 500
        var desktopActive = true
        TerminalPane.desktopOwnershipClock = { now }
        TerminalPane.isDesktopApplicationActive = { desktopActive }

        // Even when desktop was active/recent, explicit global `owner` mode claims ownership on connect across tabs.
        pane1.markDesktopInteraction()
        pane2.markDesktopInteraction()
        let owner1 = pane1.registerWritableWebClientOnConnect(connectionID: "ws-tab-1", preferredMode: .owner)
        XCTAssertEqual(owner1, .web("ws-tab-1"))
        let owner2 = pane2.registerWritableWebClientOnConnect(connectionID: "ws-tab-2", preferredMode: .owner)
        XCTAssertEqual(owner2, .web("ws-tab-2"))

        // Clean up and flip desktop inactive: explicit global `follow` mode MUST stay `.desktop` and never steal on connect or input.
        pane1.removeGridOwnershipObserver(for: "ws-tab-1")
        pane2.removeGridOwnershipObserver(for: "ws-tab-2")
        desktopActive = false
        now = 900

        let follow1 = pane1.registerWritableWebClientOnConnect(connectionID: "ws-follow-1", preferredMode: .follow)
        XCTAssertEqual(follow1, .desktop, "Global Follow Desktop must not steal ownership on connect")
        pane1.claimWebGridOwnership(connectionID: "ws-follow-1", explicit: false)
        XCTAssertEqual(pane1.gridOwner, .desktop, "Typing in Follow Desktop mode must stay in Follow Desktop")

        let follow2 = pane2.registerWritableWebClientOnConnect(connectionID: "ws-follow-2", preferredMode: .follow)
        XCTAssertEqual(follow2, .desktop, "Global Follow Desktop must persist across tab switches")

        // Verify live WebSocket query `?gridMode=follow` and `?gridMode=owner` on FeishuWebTerminalServer.
        pane1.removeGridOwnershipObserver(for: "ws-follow-1")
        pane2.removeGridOwnershipObserver(for: "ws-follow-2")
        let server = FeishuWebTerminalServer { id in
            if id == pane1.id { return (pane1, "Tab 1") }
            if id == pane2.id { return (pane2, "Tab 2") }
            return nil
        }
        try server.start(bindAddress: "127.0.0.1")
        defer { server.stop() }
        let serverPort = server.port

        let link1 = try XCTUnwrap(server.issueLink(paneID: pane1.id, writable: true))
        let link2 = try XCTUnwrap(server.issueLink(paneID: pane2.id, writable: true))
        let parsed1 = try XCTUnwrap(URLComponents(string: link1.url))
        let parsed2 = try XCTUnwrap(URLComponents(string: link2.url))
        let path1 = parsed1.path + "/?" + (parsed1.percentEncodedQuery ?? "") + "&gridMode=follow"
        let path2 = parsed2.path + "/?" + (parsed2.percentEncodedQuery ?? "") + "&gridMode=owner"

        func openWS(_ path: String) throws -> (fd: Int32, trailing: Data) {
            let box = AtomicBox<(fd: Int32, trailing: Data)?>(nil)
            let sem = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                box.value = Self.openWebSocket(port: serverPort, path: path)
                sem.signal()
            }
            while sem.wait(timeout: .now()) == .timedOut {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            return try XCTUnwrap(box.value)
        }

        let expectedFollowCtrl = FeishuWebTerminalServer.ControlMessage.gridPin(cols: 100, rows: 30).jsonText
        let expectedOwnerCtrl = FeishuWebTerminalServer.ControlMessage.gridOwner.jsonText

        // Connect Tab 1 with `&gridMode=follow` while desktop is inactive -> Frame 3 must be grid_pin(100, 30), NOT grid_owner.
        let wsFollow = try openWS(path1)
        defer { Darwin.close(wsFollow.fd) }
        let followFrames = AtomicBox<[String]>([])
        let followDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer { followDone.signal() }
            var buf = wsFollow.trailing
            while let (op, payload) = Self.readNextWSFrame(fd: wsFollow.fd, buffer: &buf) {
                if op == 0x1, let text = String(data: payload, encoding: .utf8) {
                    followFrames.value.append(text)
                } else if op == 0x8 { break }
            }
        }
        XCTAssertTrue(pollUntil(timeout: 2.0) { followFrames.value.contains(expectedFollowCtrl) })
        XCTAssertFalse(followFrames.value.contains(expectedOwnerCtrl))

        // Connect Tab 2 with `&gridMode=owner` while desktop is active -> Frame 3 must be grid_owner.
        desktopActive = true
        pane2.markDesktopInteraction()
        let wsOwner = try openWS(path2)
        defer { Darwin.close(wsOwner.fd) }
        let ownerFrames = AtomicBox<[String]>([])
        let ownerDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer { ownerDone.signal() }
            var buf = wsOwner.trailing
            while let (op, payload) = Self.readNextWSFrame(fd: wsOwner.fd, buffer: &buf) {
                if op == 0x1, let text = String(data: payload, encoding: .utf8) {
                    ownerFrames.value.append(text)
                } else if op == 0x8 { break }
            }
        }
        XCTAssertTrue(pollUntil(timeout: 2.0) { ownerFrames.value.contains(expectedOwnerCtrl) })

        Darwin.shutdown(wsFollow.fd, SHUT_RDWR)
        Darwin.shutdown(wsOwner.fd, SHUT_RDWR)
        while followDone.wait(timeout: .now()) == .timedOut {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        while ownerDone.wait(timeout: .now()) == .timedOut {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    func testWebTerminalThemeCatalogPersistenceAndDesktopAlignedChrome() {
        let zhHTML = FeishuWebTerminalHTMLTemplate.render(
            title: "ThemeTest",
            hasToken: true,
            navToken: "nav_tok",
            usesChinese: true,
            desktopThemeID: "lavender-postcard"
        )
        XCTAssertFalse(zhHTML.contains("__THEMES_JSON__"))
        XCTAssertFalse(zhHTML.contains("__DESKTOP_THEME_ID__"))
        XCTAssertTrue(zhHTML.contains(#"var _WB_DESKTOP_THEME_ID="lavender-postcard";"#))
        XCTAssertTrue(zhHTML.contains(#""id":"merino-dark""#))
        XCTAssertTrue(zhHTML.contains(#""id":"lavender-postcard""#))
        XCTAssertTrue(zhHTML.contains("fugue.wt.theme"))
        XCTAssertTrue(zhHTML.contains("fugue.wt.gridMode"))
        XCTAssertTrue(zhHTML.contains("id=\"theme-btn\""))
        XCTAssertTrue(zhHTML.contains("id=\"theme-popover\""))
        XCTAssertTrue(zhHTML.contains("id=\"nav-footer\""))
        XCTAssertTrue(zhHTML.contains("id=\"nav-filter-wrap\""))
        XCTAssertTrue(zhHTML.contains("id=\"nav-new-session-btn\""))
        XCTAssertTrue(zhHTML.contains("id=\"nav-quick-add\""))
        XCTAssertTrue(zhHTML.contains("id=\"nav-launch-popover\""))
        XCTAssertTrue(zhHTML.contains("nav-session-rows"))
        XCTAssertTrue(zhHTML.contains("外观主题"))
        XCTAssertTrue(zhHTML.contains("切换主题"))
        XCTAssertTrue(zhHTML.contains("新建会话 (⇧⌘N)"))

        let enHTML = FeishuWebTerminalHTMLTemplate.render(
            title: "ThemeTestEN",
            hasToken: true,
            navToken: "nav_tok",
            usesChinese: false
        )
        XCTAssertTrue(enHTML.contains(#"var _WB_DESKTOP_THEME_ID="merino-dark";"#))
        XCTAssertTrue(enHTML.contains("Switch Theme"))
        XCTAssertTrue(enHTML.contains("Follow Desktop"))
        XCTAssertTrue(enHTML.contains("New Session (⇧⌘N)"))
    }

    // MARK: - Wave 1 Non-Blocking I/O, Out-of-Band Control, Unmasking & Asset Caching Tests

    func testWordWideXORUnmaskingMatchesByteWiseAcrossAllAlignmentsAndLengths() {
        let mask: (UInt8, UInt8, UInt8, UInt8) = (0xA7, 0x3C, 0xF1, 0x59)
        let maskArray = [mask.0, mask.1, mask.2, mask.3]

        // Exercise empty, sub-word, exact word, odd-tail, and large payloads across unaligned source offsets (0...7)
        let lengths = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 13, 15, 16, 17, 31, 32, 33, 127, 257, 4099]
        for leadPad in 0..<8 {
            for len in lengths {
                var backing = [UInt8](repeating: 0xEE, count: leadPad + len)
                var expected = [UInt8](repeating: 0, count: len)
                for i in 0..<len {
                    let plain = UInt8((i &* 37 &+ leadPad &* 13 &+ 7) & 0xFF)
                    expected[i] = plain
                    backing[leadPad + i] = plain ^ maskArray[i & 3]
                }
                let actual = backing.withUnsafeBytes { raw -> Data in
                    let slice = UnsafeRawBufferPointer(start: raw.baseAddress!.advanced(by: leadPad), count: len)
                    return FeishuWebTerminalServer.unmaskWebSocketPayload(slice, maskKey: mask)
                }
                XCTAssertEqual(Array(actual), expected, "Mismatch at leadPad=\(leadPad), len=\(len)")
            }
        }
    }

    func testOutOfBandControlProtocolBlocksInBandOSC1989SpoofingAndUnifiesPrimaryAndSplitPanes() throws {
        let html = FeishuWebTerminalHTMLTemplate.render(
            title: "OOBControlTest",
            hasToken: true,
            wsQueryOverride: "?token=tok123"
        )
        // Verify zero empty catch {} blocks remain in the rendered HTML template
        let emptyCatchRegex = try NSRegularExpression(pattern: #"catch\s*\([^)]*\)\s*\{\s*\}"#)
        let fullRange = NSRange(html.startIndex..., in: html)
        XCTAssertEqual(emptyCatchRegex.numberOfMatches(in: html, range: fullRange), 0, "Template JS must not contain empty catch blocks")

        let sessionJS = try extractUnifiedSessionJS(from: html)
        for isPrimary in [true, false] {
            let ctx = try XCTUnwrap(JSContext())
            ctx.exceptionHandler = { _, exc in
                XCTFail("JS exception (isPrimary=\(isPrimary)): \(exc?.toString() ?? "unknown")")
            }
            ctx.evaluateScript("""
                var window = {
                  devicePixelRatio: 1,
                  innerWidth: 900,
                  getComputedStyle: function() { return { paddingLeft: '10px', paddingRight: '10px', paddingTop: '6px', paddingBottom: '6px' }; }
                };
                var document = { visibilityState: 'hidden' };
                function _wbLogError() {}
                function TextDecoder() {
                  this.decode = function(bytes) {
                    var out = '';
                    for (var i = 0; i < bytes.length; i++) out += String.fromCharCode(bytes[i]);
                    return out;
                  };
                }
                function toBytes(str) {
                  var arr = new Uint8Array(str.length);
                  for (var i = 0; i < str.length; i++) arr[i] = str.charCodeAt(i) & 0xFF;
                  return arr;
                }
                var _timers = {}, _nextT = 1;
                function setTimeout(fn, delay) { var id = _nextT++; _timers[id] = fn; return id; }
                function clearTimeout(id) { delete _timers[id]; }
                function flushTimers() {
                  var ids = Object.keys(_timers);
                  for (var i = 0; i < ids.length; i++) {
                    var fn = _timers[ids[i]];
                    delete _timers[ids[i]];
                    fn();
                  }
                }
                var _writes = [], _resizes = [], _resets = 0, _scrolledTo = [], _mobileModes = [], _gridModes = [], _writeStates = [];
                var _host = {
                  getBoundingClientRect: function() { return { width: 900, height: 500 }; },
                  clientWidth: 900, clientHeight: 500,
                  scrollTop: 0, scrollLeft: 0, scrollHeight: 0,
                  classList: { toggle: function() {} }
                };
                function Terminal(opts) {
                  this.cols = 80;
                  this.rows = 24;
                  this.options = Object.assign({ scrollback: 10000 }, opts || {});
                  this.element = { querySelector: function() { return { offsetWidth: 900, clientWidth: 900 }; } };
                  this._core = { _renderService: { dimensions: { css: { cell: { width: 8, height: 16 } } } } };
                  this.buffer = { active: { type: 'normal', viewportY: 12, baseY: 50 } };
                  this.onData = function() {};
                  this.loadAddon = function() {};
                  this.reset = function() { _resets++; };
                  this.clear = function() {};
                  this.scrollToBottom = function() {};
                  this.scrollToLine = function(line) { _scrolledTo.push(line); };
                  this.resize = function(c, r) { this.cols = c; this.rows = r; _resizes.push(c + 'x' + r); };
                  this.write = function(data, cb) { _writes.push(data); if (cb) cb(); };
                }
            """)
            ctx.evaluateScript(sessionJS)
            ctx.evaluateScript("""
                var sess = new FugueTerminalSession({
                  hostEl: _host,
                  isPrimary: \(isPrimary ? "true" : "false"),
                  hasToken: true,
                  onWriteStateChange: function(w) { _writeStates.push(w); },
                  onMobileInputMode: function(m) { _mobileModes.push(m); },
                  onGridModeChange: function(isOwner) { _gridModes.push(isOwner); }
                });
            """)

            // 1. Frame 1 write permission
            ctx.evaluateScript(#"sess.handleMessage('{"botmux":"terminal.write","write":true}');"#)
            XCTAssertEqual(ctx.evaluateScript("sess.wsHasWrite").toBool(), true)
            XCTAssertEqual(ctx.evaluateScript("_writeStates.length").toInt32(), 1)

            // 2. Untrusted PTY output containing legacy OSC 1989 OR spoofed JSON control MUST NOT trigger control actions!
            ctx.evaluateScript("""
                sess.handleMessage(toBytes('\\x1b]1989;99;33\\x07'));
                sess.handleMessage(toBytes('\\x1b]1989;mobile_input_mode;live\\x07'));
                sess.handleMessage(toBytes('{"fugue":"wt.control","type":"grid_pin","cols":40,"rows":10}'));
                flushTimers();
            """)
            XCTAssertFalse(ctx.evaluateScript("sess.fixedSize").toBool(), "In-band binary PTY bytes must NEVER flip fixedSize (isPrimary=\(isPrimary))")
            XCTAssertEqual(ctx.evaluateScript("_mobileModes.length").toInt32(), 0, "In-band binary PTY bytes must NEVER mutate mobileInputMode")
            XCTAssertEqual(ctx.evaluateScript("_writes.length").toInt32(), 3, "Binary PTY bytes pass cleanly to terminal output")

            // 3. All 6 out-of-band text JSON control messages work identically on BOTH primary & split panes
            ctx.evaluateScript("""
                sess.handleMessage('\(FeishuWebTerminalServer.ControlMessage.mobileInputMode("live").jsonText)');
                sess.handleMessage('\(FeishuWebTerminalServer.ControlMessage.gridPin(cols: 105, rows: 35).jsonText)');
                flushTimers();
            """)
            XCTAssertEqual(ctx.evaluateScript("_mobileModes[0]").toString(), "live")
            XCTAssertTrue(ctx.evaluateScript("sess.fixedSize").toBool())
            XCTAssertEqual(ctx.evaluateScript("sess.term.cols").toInt32(), 105)
            XCTAssertEqual(ctx.evaluateScript("sess.term.rows").toInt32(), 35)

            ctx.evaluateScript("""
                sess.handleMessage('\(FeishuWebTerminalServer.ControlMessage.gridFollower(cols: 112, rows: 36).jsonText)');
                flushTimers();
            """)
            XCTAssertEqual(ctx.evaluateScript("sess.term.cols").toInt32(), 112)
            XCTAssertEqual(ctx.evaluateScript("sess.term.rows").toInt32(), 36)

            ctx.evaluateScript("""
                sess.handleMessage('\(FeishuWebTerminalServer.ControlMessage.gridScaled(cols: 96, rows: 28).jsonText)');
                flushTimers();
            """)
            XCTAssertEqual(ctx.evaluateScript("sess.term.cols").toInt32(), 96)
            XCTAssertEqual(ctx.evaluateScript("sess.term.rows").toInt32(), 28)

            ctx.evaluateScript("""
                sess.handleMessage('\(FeishuWebTerminalServer.ControlMessage.history(prepended: 40).jsonText)');
                sess.handleMessage(toBytes('history-snapshot-body'));
            """)
            XCTAssertEqual(ctx.evaluateScript("_resets").toInt32(), 1, "History control + binary snapshot must reset and anchor scroll")
            XCTAssertEqual(ctx.evaluateScript("_scrolledTo[0]").toInt32(), 52, "Scroll anchor must preserve viewportY (12) + prepended (40)")

            ctx.evaluateScript("""
                sess.handleMessage('\(FeishuWebTerminalServer.ControlMessage.gridOwner.jsonText)');
            """)
            XCTAssertFalse(ctx.evaluateScript("sess.fixedSize").toBool(), "grid_owner must exit fixed-grid mode identically on primary & split panes")
        }
    }

    @MainActor
    func testStopIsNonBlockingOnMainActorWithActiveWebSocketClients() throws {
        _ = NSApplication.shared
        let originalShell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        let suite = TestDefaults.name("FugueWTNonBlockingStop-" + UUID().uuidString)
        let defaults = TestDefaults.suite(suite)!
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        defer {
            model.closeAll()
            if let originalShell { setenv("SHELL", originalShell, 1) } else { unsetenv("SHELL") }
            defaults.removeTestSuite(named: suite)
        }

        let paneID = model.tabs[0].focused
        let server = FeishuWebTerminalServer { [weak model] id in
            guard let model, !model.isClosed, let found = model.panes[id], !found.isClosed else { return nil }
            return (pane: found, title: "NonBlockingStop")
        }
        try server.start(bindAddress: "127.0.0.1")
        let serverPort = server.port
        let link = try XCTUnwrap(server.issueLink(paneID: paneID, writable: true))
        let parsed = try XCTUnwrap(URLComponents(string: link.url))
        let wsPath = parsed.path + "/?" + (parsed.percentEncodedQuery ?? "")

        // Open 3 live WebSocket clients that intentionally stall without closing
        var fds: [Int32] = []
        defer { for fd in fds { Darwin.close(fd) } }
        for _ in 0..<3 {
            let box = AtomicBox<(fd: Int32, trailing: Data)?>(nil)
            let sem = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                box.value = Self.openWebSocket(port: serverPort, path: wsPath)
                sem.signal()
            }
            while sem.wait(timeout: .now()) == .timedOut {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            let client = try XCTUnwrap(box.value)
            fds.append(client.fd)
        }
        XCTAssertTrue(pollUntil(timeout: 2.0) { server.activeConnectionCount == 3 })

        // Calling stop() on @MainActor must return almost immediately (< 0.25s), never stalling for 2s!
        let t0 = ProcessInfo.processInfo.systemUptime
        server.stop()
        let elapsed = ProcessInfo.processInfo.systemUptime - t0
        XCTAssertLessThan(elapsed, 0.25, "FeishuWebTerminalServer.stop() must be non-blocking on MainActor (took \(elapsed)s)")
        XCTAssertFalse(server.isRunning)
        XCTAssertEqual(server.port, 0)
    }

    func testTemplateHTMLUsesPreGzippedAssetAndMemoryCache() throws {
        // Confirm bundle ships pre-gzipped index.html.gz and NOT uncompressed index.html
        let gzURL = FugueResources.bundle?.url(forResource: "index.html", withExtension: "gz", subdirectory: "WebTerminalAssets")
        let plainURL = FugueResources.bundle?.url(forResource: "index", withExtension: "html", subdirectory: "WebTerminalAssets")
        XCTAssertNotNil(gzURL, "Bundle must contain pre-gzipped WebTerminalAssets/index.html.gz")
        XCTAssertNil(plainURL, "Uncompressed WebTerminalAssets/index.html must be removed to save bundle size")
        if let gzURL {
            let gzSize = try Data(contentsOf: gzURL).count
            XCTAssertLessThan(gzSize, 111_000, "Pre-gzipped index.html.gz should be compact (about 110.3 KB with the desktop layout's switcher, find bar, menus, drag and drop, the phone's sheets and its two-screen Terminal mode and the list both modes draw; the palette loads separately; the served copy leaves out whole-line comments), got \(gzSize) B")
        }

        let first = try XCTUnwrap(FeishuWebTerminalAssets.templateHTML())
        let second = try XCTUnwrap(FeishuWebTerminalAssets.templateHTML())
        XCTAssertEqual(first, second)
        XCTAssertGreaterThan(first.utf8.count, 100_000)
        XCTAssertTrue(first.contains("FugueTerminalSession"))
    }

    private static func countOpenFileDescriptors() -> Int {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd") else {
            return -1
        }
        return entries.count
    }

    @MainActor
    func testRepeatedHTTPAndWebSocketCyclesDoNotLeakFileDescriptors() throws {
        _ = NSApplication.shared
        let originalShell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        let suite = TestDefaults.name("FugueWTFDLeak-" + UUID().uuidString)
        let defaults = TestDefaults.suite(suite)!
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        defer {
            model.closeAll()
            if let originalShell { setenv("SHELL", originalShell, 1) } else { unsetenv("SHELL") }
            defaults.removeTestSuite(named: suite)
        }

        let paneID = model.tabs[0].focused
        let server = FeishuWebTerminalServer { [weak model] id in
            guard let model, !model.isClosed, let found = model.panes[id], !found.isClosed else { return nil }
            return (pane: found, title: "FDLeakCheck")
        }
        try server.start(bindAddress: "127.0.0.1")
        defer { server.stop() }
        let serverPort = server.port
        let link = try XCTUnwrap(server.issueLink(paneID: paneID, writable: true))
        let parsed = try XCTUnwrap(URLComponents(string: link.url))
        let query = parsed.percentEncodedQuery ?? ""
        let pagePath = parsed.path + "?" + query
        let wsPath = parsed.path + "/?" + query

        // Warm up 2 requests so lazy caches/queues settle before baseline FD measurement
        for _ in 0..<2 {
            let sem = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                _ = Self.rawHTTPRequest(port: serverPort, rawRequest: "GET /_assets/xterm.min.css HTTP/1.1\r\nHost: 127.0.0.1:\(serverPort)\r\n\r\n")
                sem.signal()
            }
            while sem.wait(timeout: .now()) == .timedOut {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
        }
        XCTAssertTrue(pollUntil(timeout: 2.0) { server.activeConnectionCount == 0 })
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        let baselineFDs = Self.countOpenFileDescriptors()
        XCTAssertGreaterThan(baselineFDs, 0)

        // Run 40 HTTP requests (static assets + HTML + 404s) and 10 WebSocket open/close cycles
        let totalCycles = 50
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer { sem.signal() }
            for i in 0..<40 {
                let path = (i % 3 == 0) ? pagePath : ((i % 3 == 1) ? "/_assets/xterm.min.css" : "/nonexistent")
                _ = Self.rawHTTPRequest(port: serverPort, rawRequest: "GET \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(serverPort)\r\n\r\n")
            }
            for _ in 0..<10 {
                if let ws = Self.openWebSocket(port: serverPort, path: wsPath) {
                    Self.sendMaskedWSFrame(fd: ws.fd, opcode: 0x8, payload: Data([0x03, 0xE8]))
                    Darwin.shutdown(ws.fd, SHUT_RDWR)
                    Darwin.close(ws.fd)
                }
            }
        }
        while sem.wait(timeout: .now()) == .timedOut {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }

        XCTAssertTrue(pollUntil(timeout: 3.0) { server.activeConnectionCount == 0 })
        // Drain server ioQueue so asynchronous DispatchSource cancel handlers finish Darwin.close(sock)
        let drainSem = DispatchSemaphore(value: 0)
        server.ioQueue.async { drainSem.signal() }
        while drainSem.wait(timeout: .now()) == .timedOut {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        let finalFDs = Self.countOpenFileDescriptors()
        XCTAssertLessThan(
            finalFDs - baselineFDs,
            10,
            "Server leaked socket FDs across \(totalCycles) HTTP+WS cycles (baseline=\(baselineFDs), final=\(finalFDs))"
        )
    }

    @MainActor
    func testClosingConnectionDropsPendingMainActorActions() throws {
        var pair: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
        defer { if pair[1] >= 0 { Darwin.close(pair[1]) } }

        let ioQueue = DispatchQueue(label: "fugue.wt.test.close-actions")
        let conn = FeishuWebTerminalServer.Connection(pair[0], ioQueue: ioQueue)
        let executedBox = AtomicBox<Int>(0)

        // Enqueue actions and immediately close before MainActor drains the queued Task
        conn.enqueueMainActorAction {
            executedBox.value += 1
        }
        conn.enqueueMainActorAction {
            executedBox.value += 1
        }
        conn.close()

        // Wait for both ioQueue teardown and MainActor drain tick
        let ioDone = DispatchSemaphore(value: 0)
        ioQueue.async { ioDone.signal() }
        while ioDone.wait(timeout: .now()) == .timedOut {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        // Verify actions queued before/after close never execute once closed
        conn.enqueueMainActorAction {
            executedBox.value += 1
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(executedBox.value, 0, "Pending MainActor actions must be dropped when Connection closes")
    }

    func testPermanentWebShellPortalCookieRedirectClosedPaneFallbackAndRotationRevocation() async throws {
        let suite = TestDefaults.name("fugue-perm-webshell-" + UUID().uuidString)
        defer { TestDefaults.suite(suite)?.removeTestSuite(named: suite) }

        let (model, pane1, pane2, pane1ID, pane2ID): (WorkspaceModel, TerminalPane, TerminalPane, UUID, UUID) = await MainActor.run {
            let testDefaults = TestDefaults.suite(suite)!
            let model = WorkspaceModel(cwd: "/tmp", defaults: testDefaults, startShell: false)
            let idleCmd = TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"])
            model.newTab(cwd: "/tmp", command: idleCmd)
            let pane1 = model.focusedPane!
            model.newTab(cwd: "/tmp", command: idleCmd)
            let pane2 = model.focusedPane!
            return (model, pane1, pane2, pane1.id, pane2.id)
        }
        defer {
            Task { @MainActor in model.closeAll() }
        }

        let server = FeishuWebTerminalServer { id in
            if id == pane1ID, !pane1.isClosed { return (pane: pane1, title: "Pane 1") }
            if id == pane2ID, !pane2.isClosed { return (pane: pane2, title: "Pane 2") }
            return nil
        }
        server.navigator = FeishuWebTerminalNavigator(
            tree: { current in WebTerminalWorkspace(models: [model]).tree(current: current) },
            perform: { current, origin, req in WebTerminalWorkspace(models: [model]).perform(current: current, origin: origin, request: req) },
            defaultPane: { pane1ID }
        )
        try server.start(bindAddress: "127.0.0.1", preferredPort: 0)
        defer { server.stop() }
        let port = server.port

        let initialToken = "permanent_secret_token_0123456789abcdef"
        server.setPermanentAccessToken(initialToken)

        func rawHTTP(_ request: String) async throws -> String {
            try await Task.detached(priority: .userInitiated) {
                let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
                guard fd >= 0 else {
                    throw NSError(domain: "TestHTTP", code: 1)
                }
                defer { Darwin.close(fd) }
                var tv = timeval(tv_sec: 3, tv_usec: 0)
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                var sin = sockaddr_in()
                sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                sin.sin_family = sa_family_t(AF_INET)
                sin.sin_port = port.bigEndian
                inet_pton(AF_INET, "127.0.0.1", &sin.sin_addr)
                let connected = withUnsafePointer(to: &sin) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                guard connected == 0 else {
                    throw NSError(domain: "TestHTTP", code: 2)
                }
                let bytes = Array(request.utf8)
                _ = bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
                var received = Data()
                var buf = [UInt8](repeating: 0, count: 4096)
                while true {
                    let n = Darwin.recv(fd, &buf, buf.count, 0)
                    if n > 0 { received.append(contentsOf: buf.prefix(n)) }
                    else { break }
                }
                return String(decoding: received, as: UTF8.self)
            }.value
        }

        // 1. Wrong token is rejected with 403.
        let badResp = try await rawHTTP("GET /w?token=wrong HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n\r\n")
        XCTAssertTrue(badResp.hasPrefix("HTTP/1.1 403"), badResp)

        // 2. Valid permanent token redirects 302 to default active pane and sets 30-day HttpOnly workspace cookie.
        let okResp = try await rawHTTP("GET /w?token=\(initialToken) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n\r\n")
        XCTAssertTrue(okResp.hasPrefix("HTTP/1.1 302"), okResp)
        XCTAssertTrue(okResp.contains("Location: /s/\(pane1ID.uuidString.lowercased())\r\n"), okResp)
        let setCookieLine = try XCTUnwrap(
            okResp.components(separatedBy: "\r\n").first(where: { $0.lowercased().hasPrefix("set-cookie: \(FeishuWebTerminalServer.permanentCookieName)=") })
        )
        XCTAssertTrue(setCookieLine.contains("HttpOnly"), setCookieLine)
        XCTAssertTrue(setCookieLine.contains("Path=/;"), setCookieLine)
        let cookiePair = String(setCookieLine.dropFirst("Set-Cookie: ".count).split(separator: ";").first ?? "")

        // 3. Explicit &pane= deep link lands on pane2.
        let deepResp = try await rawHTTP("GET /w?token=\(initialToken)&pane=\(pane2ID.uuidString.lowercased()) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n\r\n")
        XCTAssertTrue(deepResp.hasPrefix("HTTP/1.1 302"), deepResp)
        XCTAssertTrue(deepResp.contains("Location: /s/\(pane2ID.uuidString.lowercased())\r\n"), deepResp)

        // 4. Subsequent GET /s/<pane1> authenticated solely by the permanent workspace cookie returns 200 HTML with manifest link.
        let pageResp = try await rawHTTP("GET /s/\(pane1ID.uuidString.lowercased()) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nCookie: \(cookiePair)\r\nConnection: close\r\n\r\n")
        XCTAssertTrue(pageResp.hasPrefix("HTTP/1.1 200"), pageResp)
        XCTAssertTrue(pageResp.contains(#"<link rel="manifest" href="/manifest.json">"#))

        // 5. GET /manifest.json returns valid standalone PWA manifest pointing to /w.
        let manifestResp = try await rawHTTP("GET /manifest.json HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n\r\n")
        XCTAssertTrue(manifestResp.hasPrefix("HTTP/1.1 200"), manifestResp)
        XCTAssertTrue(manifestResp.contains(#""start_url":"\/w""#) || manifestResp.contains(#""start_url":"/w""#), manifestResp)

        // 6. Visiting a closed pane UUID with the permanent cookie gracefully redirects back to /w instead of 410.
        let closedResp = try await rawHTTP("GET /s/\(UUID().uuidString.lowercased()) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nCookie: \(cookiePair)\r\nConnection: close\r\n\r\n")
        XCTAssertTrue(closedResp.hasPrefix("HTTP/1.1 302"), closedResp)
        XCTAssertTrue(closedResp.contains("Location: /w\r\n"), closedResp)

        // 7. Rotating the permanent token immediately invalidates both old ?token= and existing workspace cookies.
        server.setPermanentAccessToken("rotated_secret_token_fedcba9876543210")
        let revokedTokenResp = try await rawHTTP("GET /w?token=\(initialToken) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n\r\n")
        XCTAssertTrue(revokedTokenResp.hasPrefix("HTTP/1.1 403"), revokedTokenResp)
        let revokedCookieResp = try await rawHTTP("GET /s/\(pane1ID.uuidString.lowercased()) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nCookie: \(cookiePair)\r\nConnection: close\r\n\r\n")
        XCTAssertTrue(revokedCookieResp.hasPrefix("HTTP/1.1 403"), revokedCookieResp)

        await MainActor.run { model.closeAll() }
    }

    @MainActor
    func testStandalonePermanentWebShellWorksWithoutFeishuAndSurvivesDisconnect() throws {
        let suite = TestDefaults.name("fugue-standalone-webshell-" + UUID().uuidString)
        let testDefaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { testDefaults.removeTestSuite(named: suite) }

        let coordinator = FeishuBridgeCoordinator(defaults: testDefaults, modelsProvider: { [] })
        defer { coordinator.stop() }

        XCTAssertFalse(coordinator.preferences.hasCredentials)
        XCTAssertNil(coordinator.permanentWebShellURL)

        coordinator.setWebShellEnabled(true)
        let url1 = try XCTUnwrap(coordinator.permanentWebShellURL)
        XCTAssertTrue(url1.contains("/w?token="), url1)
        let paneID = UUID()
        let deepURL = try XCTUnwrap(coordinator.permanentWebShellURL(for: paneID))
        XCTAssertTrue(deepURL.contains("pane=\(paneID.uuidString.lowercased())"), deepURL)

        let qrText = try XCTUnwrap(FeishuQRCodeGenerator.generateTerminalString(from: url1))
        XCTAssertTrue(qrText.contains("█") || qrText.contains("▀") || qrText.contains("▄"))

        // Disconnecting Feishu bot preserves standalone Web Shell enabled state.
        coordinator.disconnectBot()
        XCTAssertTrue(coordinator.preferences.webShellEnabled)
        XCTAssertNotNil(coordinator.permanentWebShellURL)

        // Rotating produces a distinct permanent URL.
        let url2 = try XCTUnwrap(coordinator.rotatePermanentWebShellURL())
        XCTAssertNotEqual(url1, url2)

        // Turning off Web Shell stops issuing permanent URLs.
        coordinator.setWebShellEnabled(false)
        XCTAssertNil(coordinator.permanentWebShellURL)

        // Settings search discovers Web Shell; "remote server" is the Remote Hosts page's alone.
        let nav = SettingsNavigation()
        nav.query = "web shell"
        XCTAssertTrue(nav.results.contains { $0.id == "web-shell-permanent" })
        nav.query = "remote server"
        XCTAssertTrue(nav.results.contains { $0.id == "remote-hosts" })
        XCTAssertEqual(Set(nav.results.map(\.page)), [.remoteHosts], nav.results.map(\.id).description)

    }

    func testMobileTabTapDoesNotExposeCloseButtonUntilLeftSwiped() throws {
        let html = try XCTUnwrap(FeishuWebTerminalAssets.templateHTML())
        // 1. Mobile .nav-close stays hidden and non-interactive until .nav-item.swiped is active.
        XCTAssertTrue(
            html.contains("#nav-panel .nav-close{position:absolute;top:0;right:0;bottom:0;width:76px;background:var(--wt-err);color:var(--wt-bg);font-weight:600;display:inline-flex;align-items:center;justify-content:center;opacity:0;visibility:hidden;pointer-events:none;"),
            "Touch tab close button must stay invisible and non-interactive until left-swiped"
        )
        XCTAssertTrue(
            html.contains("#nav-panel .nav-item.swiped>.nav-close{opacity:1;visibility:visible;pointer-events:auto;"),
            "Left-swiping a tab must reveal its touch close button"
        )
        // 2. Mobile tab tap (:active/:hover) must keep an opaque surface background so the close action underneath never bleeds through.
        XCTAssertFalse(
            html.contains("#nav-panel .nav-item>.nav-row:hover,#nav-panel .nav-item>.nav-row:active{background:var(--wt-hover)}"),
            "Translucent hover/active background would expose the red close button underneath on mobile tap"
        )
        XCTAssertTrue(
            html.contains("#nav-panel .nav-item>.nav-row:hover,#nav-panel .nav-item>.nav-row:active{background:linear-gradient(var(--wt-hover),var(--wt-hover)),var(--wt-surf)}"),
            "Tab row hover/active must composite over opaque --wt-surf"
        )
        // 3. Desktop hover/focus-within close button is gated away from touch devices.
        XCTAssertTrue(html.contains("@media (hover:hover) and (pointer:fine){"))
        XCTAssertTrue(html.contains("body:not(.touch) #nav-panel .nav-item:hover>.nav-close,body:not(.touch) #nav-panel .nav-item:focus-within>.nav-close"))
        // 4. Swipe helper disables swiping when only 1 tab remains and clears swiped state across rows and drawer close.
        XCTAssertTrue(html.contains("swipeable(item,t.id,tabCount>=2)"))
        XCTAssertTrue(html.contains("function clearSwiped(){"))
    }

    func testProgramIconTileAssetServingAndValidation() throws {
        let pngMagic = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        for filename in [
            "icon-claude-d.png",
            "icon-claude-l.png",
            "icon-codex-d.png",
            "icon-antigravity-d.png",
            "icon-cursor-d.png",
            "icon-trae-d.png",
            "icon-terminal-d.png",
            "icon-terminal-l.png",
        ] {
            let resolved = try XCTUnwrap(FeishuWebTerminalAssets.asset(named: filename, preferGzip: true), filename)
            XCTAssertEqual(resolved.descriptor.contentType, "image/png", filename)
            XCTAssertFalse(resolved.isGzipped, "PNG icon tiles must be served uncompressed")
            XCTAssertTrue(resolved.body.starts(with: pngMagic), "Expected valid PNG magic bytes for \(filename)")
            XCTAssertGreaterThan(resolved.body.count, 200, filename)
            XCTAssertFalse(resolved.descriptor.etag.isEmpty, filename)
        }

        // Unknown IDs, wrong theme suffixes, and traversal attempts must never resolve.
        for bad in [
            "icon-unknown-agent-d.png",
            "icon-claude-x.png",
            "icon--d.png",
            "icon-../etc-d.png",
            "icon-CLAUDE-d.png",
            "icon-claude.png",
        ] {
            XCTAssertNil(FeishuWebTerminalAssets.asset(named: bad, preferGzip: false), "Expected nil for \(bad)")
        }

        // Serve a real PNG over HTTP (both root `/_assets/` and proxy-prefixed `/relay/_assets/`) + verify 304 ETag and 404.
        let server = FeishuWebTerminalServer { _ in nil }
        try server.start(bindAddress: "127.0.0.1")
        defer { server.stop() }
        let port = server.port

        func fetchRaw(_ path: String, extraHeaders: String = "") throws -> Data {
            let req = "GET \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\(extraHeaders)Connection: close\r\n\r\n"
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { throw NSError(domain: "IconHTTP", code: 1) }
            defer { Darwin.close(fd) }
            var tv = timeval(tv_sec: 3, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            var sin = sockaddr_in()
            sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            sin.sin_family = sa_family_t(AF_INET)
            sin.sin_port = port.bigEndian
            inet_pton(AF_INET, "127.0.0.1", &sin.sin_addr)
            let connected = withUnsafePointer(to: &sin) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard connected == 0 else { throw NSError(domain: "IconHTTP", code: 2) }
            let reqBytes = Array(req.utf8)
            _ = reqBytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
            var received = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.recv(fd, &buf, buf.count, 0)
                if n > 0 { received.append(contentsOf: buf.prefix(n)) } else { break }
            }
            return received
        }

        let sep = Data("\r\n\r\n".utf8)
        let okRaw = try fetchRaw("/_assets/icon-claude-d.png")
        let sepRange = try XCTUnwrap(okRaw.range(of: sep))
        let okHead = String(decoding: okRaw[..<sepRange.lowerBound], as: UTF8.self)
        let okBody = okRaw[sepRange.upperBound...]
        XCTAssertTrue(okHead.hasPrefix("HTTP/1.1 200 OK"), okHead)
        XCTAssertTrue(okHead.contains("Content-Type: image/png"), okHead)
        XCTAssertTrue(okBody.starts(with: pngMagic))

        // The pane header's glyph: a mask, the terminal's for a glyph the app does not have.
        for name in ["hdr-codex.svg", "hdr-python.svg", "hdr-nope.svg"] {
            let raw = try fetchRaw("/_assets/" + name)
            let split = try XCTUnwrap(raw.range(of: sep), name)
            XCTAssertTrue(String(decoding: raw[..<split.lowerBound], as: UTF8.self).hasPrefix("HTTP/1.1 200 OK"), name)
            XCTAssertTrue(raw[split.upperBound...].starts(with: pngMagic), name)
        }
        XCTAssertEqual(ProgramIconCatalog.headerPNG(id: "nope"), nil)
        XCTAssertNotNil(ProgramIconCatalog.headerPNG(id: "terminal"))

        let relayRaw = try fetchRaw("/relay/abc/_assets/icon-antigravity-l.png")
        let relaySep = try XCTUnwrap(relayRaw.range(of: sep))
        let relayHead = String(decoding: relayRaw[..<relaySep.lowerBound], as: UTF8.self)
        let relayBody = relayRaw[relaySep.upperBound...]
        XCTAssertTrue(relayHead.hasPrefix("HTTP/1.1 200 OK"), relayHead)
        XCTAssertTrue(relayBody.starts(with: pngMagic))

        let notModifiedRaw = try fetchRaw("/_assets/icon-claude-d.png", extraHeaders: "If-None-Match: \"icon-claude-d-v1\"\r\n")
        XCTAssertTrue(String(decoding: notModifiedRaw, as: UTF8.self).hasPrefix("HTTP/1.1 304"))

        let missingRaw = try fetchRaw("/_assets/icon-nonexistent-d.png")
        XCTAssertTrue(String(decoding: missingRaw, as: UTF8.self).hasPrefix("HTTP/1.1 404"))
    }

    func testDesktopSidebarParityProgramIconsWorkingDotsAndHoverClose() throws {
        let html = try XCTUnwrap(FeishuWebTerminalAssets.templateHTML())
        // 1. Template exposes asset base for program icon tiles and renders icon stacks + unseen badge.
        XCTAssertTrue(html.contains(#"var _WB_ASSET_BASE="__ASSET_BASE__";"#))
        XCTAssertTrue(html.contains("function programIconURL(iconId,hdr){"))
        XCTAssertTrue(html.contains("function createIconStack(icons,opts){"))
        XCTAssertTrue(html.contains(".nav-icon-stack.n2 .nav-icon-tile.t0,.nav-icon-stack.n3 .nav-icon-tile.t0{left:0;z-index:3;transform:rotate(-5deg)}"))
        XCTAssertTrue(html.contains(".nav-unseen{"))

        // 2. Trailing slot shows animated 3 working dots and swaps to hover close × on desktop (a split tab is one row).
        XCTAssertTrue(html.contains("@keyframes wt-wdots{"))
        XCTAssertTrue(html.contains("function createWorkingDots(){"))
        XCTAssertTrue(html.contains("body:not(.touch) #nav-panel .nav-item:hover>.nav-row .nav-working-dots"))
        XCTAssertTrue(html.contains("body:not(.touch) #nav-panel .nav-item:hover>.nav-close"))
        XCTAssertTrue(html.contains("function openTabContextMenu(tab,anchorX,anchorY,canClose){"))

        // 3. Desktop fine-pointer browsers (even with touch screens) are not misclassified as touch-only.
        XCTAssertTrue(html.contains("!(window.matchMedia&&window.matchMedia('(hover:hover) and (pointer:fine)').matches)"))

        // 4. Rendered HTML substitutes _WB_ASSET_BASE cleanly with proxy prefix.
        let rendered = FeishuWebTerminalHTMLTemplate.render(title: "Claude", hasToken: true, assetBase: "/relay/u/_assets")
        XCTAssertTrue(rendered.contains(#"var _WB_ASSET_BASE="/relay/u/_assets";"#))
        XCTAssertFalse(rendered.contains("__ASSET_BASE__"))
    }

    @MainActor
    func testAutomatedTerminalReportsFocusAndMouseMotionDoNotStealGridOwnership() throws {
        // 1. Pure classifier checks: automated xterm.js query replies are dropped; focus & passive hover never steal ownership.
        let automatedReplies = [
            "\u{1B}[?1;2c",
            "\u{1B}[>0;276;0c",
            "\u{1B}[24;1R",
            "\u{1B}[?24;1R",
            "\u{1B}[0n",
            "\u{1B}[?2026;2$y",
            "\u{1B}[?31u",
            "\u{1B}]11;rgb:1a1a/1b1b/2626\u{07}",
            "\u{1B}]10;rgb:ffff/ffff/ffff\u{1B}\\",
            "\u{1B}P>|xterm.js(5.5.0)\u{1B}\\",
            "\u{1B}[?1;2c\u{1B}[24;1R",
        ]
        for reply in automatedReplies {
            XCTAssertTrue(FeishuWebTerminalServer.isAutomatedTerminalReport(reply), "Should classify as automated report: \(reply.debugDescription)")
            XCTAssertFalse(FeishuWebTerminalServer.shouldClaimWebGridOwnership(forInput: reply), "Automated report must not claim ownership")
        }

        let nonClaimingEvents = [
            "\u{1B}[I",
            "\u{1B}[O",
            "\u{1B}[<35;12;8M",
            "\u{1B}[<39;40;10M",
        ]
        for event in nonClaimingEvents {
            XCTAssertFalse(FeishuWebTerminalServer.isAutomatedTerminalReport(event))
            XCTAssertFalse(FeishuWebTerminalServer.shouldClaimWebGridOwnership(forInput: event), "Non-writing event must not claim ownership: \(event.debugDescription)")
        }

        let genuineUserInputs = [
            "a",
            "\r",
            "\u{03}",
            "\u{1B}[A",
            "\u{1B}[13;2u",
            "\u{1B}[1;2R",
            "\u{1B}[<0;12;8M",
            "hello",
        ]
        for input in genuineUserInputs {
            XCTAssertFalse(FeishuWebTerminalServer.isAutomatedTerminalReport(input), "User input must never be dropped: \(input.debugDescription)")
            XCTAssertTrue(FeishuWebTerminalServer.shouldClaimWebGridOwnership(forInput: input), "User input must claim ownership: \(input.debugDescription)")
        }

        // 2. Live WebSocket verification: desktop-owned pane stays desktop-owned on DA/CPR/OSC11/Focus-Out/hover,
        //    and hands off cleanly only on genuine user typing.
        _ = NSApplication.shared
        let originalShell = ProcessInfo.processInfo.environment["SHELL"]
        let originalActive = TerminalPane.isDesktopApplicationActive
        let originalClock = TerminalPane.desktopOwnershipClock
        setenv("SHELL", "/bin/sh", 1)
        let fakeNow: TimeInterval = 500.0
        TerminalPane.isDesktopApplicationActive = { true }
        TerminalPane.desktopOwnershipClock = { fakeNow }
        let suite = TestDefaults.name("FugueWTPingPong-" + UUID().uuidString)
        let defaults = TestDefaults.suite(suite)!
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        defer {
            TerminalPane.isDesktopApplicationActive = originalActive
            TerminalPane.desktopOwnershipClock = originalClock
            model.closeAll()
            if let originalShell { setenv("SHELL", originalShell, 1) } else { unsetenv("SHELL") }
            defaults.removeTestSuite(named: suite)
        }

        let paneID = model.tabs[0].focused
        let pane = try XCTUnwrap(model.panes[paneID])
        pane.recordDesktopSize(columns: 104, rows: 32, cellWidth: 16, cellHeight: 32)
        pane.resize(columns: 104, rows: 32, cellWidth: 16, cellHeight: 32)
        pane.markDesktopInteraction(reclaimSize: false)

        let server = FeishuWebTerminalServer { [weak model] id in
            guard let model, !model.isClosed, let found = model.panes[id], !found.isClosed else { return nil }
            return (pane: found, title: "PingPongGuard")
        }
        try server.start(bindAddress: "127.0.0.1")
        defer { server.stop() }
        let serverPort = server.port
        let link = try XCTUnwrap(server.issueLink(paneID: paneID, writable: true))
        let parsed = try XCTUnwrap(URLComponents(string: link.url))
        let wsPath = parsed.path + "/?" + (parsed.percentEncodedQuery ?? "") + "&gridMode=follow"

        let box = AtomicBox<(fd: Int32, trailing: Data)?>(nil)
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            box.value = Self.openWebSocket(port: serverPort, path: wsPath)
            sem.signal()
        }
        while sem.wait(timeout: .now()) == .timedOut {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        let client = try XCTUnwrap(box.value)
        defer { Darwin.close(client.fd) }

        let frames = AtomicBox<[String]>([])
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer { done.signal() }
            var buf = client.trailing
            while let (op, payload) = Self.readNextWSFrame(fd: client.fd, buffer: &buf) {
                if op == 0x1, let text = String(data: payload, encoding: .utf8) {
                    frames.value.append(text)
                } else if op == 0x8 { break }
            }
        }
        let pin104 = FeishuWebTerminalServer.ControlMessage.gridPin(cols: 104, rows: 32).jsonText
        let ownerCtrl = FeishuWebTerminalServer.ControlMessage.gridOwner.jsonText
        XCTAssertTrue(pollUntil(timeout: 2.0) { frames.value.contains(pin104) })

        // Switch out of manual follow by letting desktop own naturally via explicit yield(explicitFollow: false)
        // or connecting a second auto client while desktop reclaims.
        let link2 = try XCTUnwrap(server.issueLink(paneID: paneID, writable: true))
        let parsed2 = try XCTUnwrap(URLComponents(string: link2.url))
        let wsPath2 = parsed2.path + "/?" + (parsed2.percentEncodedQuery ?? "")
        let box2 = AtomicBox<(fd: Int32, trailing: Data)?>(nil)
        let sem2 = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            box2.value = Self.openWebSocket(port: serverPort, path: wsPath2)
            sem2.signal()
        }
        while sem2.wait(timeout: .now()) == .timedOut {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        let client2 = try XCTUnwrap(box2.value)
        defer { Darwin.close(client2.fd) }
        let frames2 = AtomicBox<[String]>([])
        let done2 = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer { done2.signal() }
            var buf = client2.trailing
            while let (op, payload) = Self.readNextWSFrame(fd: client2.fd, buffer: &buf) {
                if op == 0x1, let text = String(data: payload, encoding: .utf8) {
                    frames2.value.append(text)
                } else if op == 0x8 { break }
            }
        }
        XCTAssertTrue(pollUntil(timeout: 2.0) { frames2.value.contains(ownerCtrl) })

        // Desktop reclaims ownership -> client2 becomes pinned follower (104x32).
        pane.markDesktopInteraction(reclaimSize: true)
        XCTAssertTrue(pollUntil(timeout: 2.0) { pane.gridOwner == .desktop && frames2.value.contains(pin104) })
        let ownerCountBefore = frames2.value.filter { $0 == ownerCtrl }.count

        // Automated terminal replies, Focus-Out, and passive mouse hover must NOT steal ownership back to Web!
        for seq in ["\u{1B}[?1;2c", "\u{1B}[24;1R", "\u{1B}]11;rgb:1a1a/1b1b/2626\u{07}", "\u{1B}[O", "\u{1B}[I", "\u{1B}[<35;10;10M"] {
            let body = try JSONSerialization.data(withJSONObject: ["type": "input", "data": seq])
            Self.sendMaskedWSFrame(fd: client2.fd, opcode: 0x1, payload: body)
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        XCTAssertEqual(pane.gridOwner, .desktop, "Automated xterm reports, focus events, and hover motion must NOT steal grid ownership")
        XCTAssertEqual(frames2.value.filter { $0 == ownerCtrl }.count, ownerCountBefore)

        // Genuine user typing DOES claim ownership cleanly once.
        let keyBody = try JSONSerialization.data(withJSONObject: ["type": "input", "data": "x"])
        Self.sendMaskedWSFrame(fd: client2.fd, opcode: 0x1, payload: keyBody)
        XCTAssertTrue(pollUntil(timeout: 2.0) {
            pane.gridOwner != .desktop && frames2.value.filter { $0 == ownerCtrl }.count > ownerCountBefore
        })

        // 3. Frontend HTML checks: filters automated terminal reports, drops follower focus reports, and gates resize until Frame 3.
        let html = try XCTUnwrap(FeishuWebTerminalAssets.templateHTML())
        XCTAssertTrue(html.contains("_WB_TERM_REPORT_RE"))
        XCTAssertTrue(html.contains("_WB_FOCUS_REPORT_RE"))
        XCTAssertTrue(html.contains("if(_WB_TERM_REPORT_RE.test(d))return;"))
        XCTAssertTrue(html.contains("if(this.fixedSize&&_WB_FOCUS_REPORT_RE.test(d))return;"))
        XCTAssertTrue(html.contains("if(!this.ws||this.ws.readyState!==1||this.fixedSize||!this.gridAssigned)return;"))

        Darwin.shutdown(client.fd, SHUT_RDWR)
        Darwin.shutdown(client2.fd, SHUT_RDWR)
        while done.wait(timeout: .now()) == .timedOut {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        while done2.wait(timeout: .now()) == .timedOut {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    func testMobileTouchResponsivenessInertiaKeyboardAndGestures() throws {
        let html = try XCTUnwrap(FeishuWebTerminalAssets.templateHTML())

        // 1. Mobile keyboard bar tracks visualViewport resize + scroll on rAF with GPU translate3d and no sluggish transform transition.
        XCTAssertTrue(html.contains("transform:translate3d(0,calc(0px - var(--keyboard-inset,0px)),0);will-change:transform"))
        XCTAssertTrue(html.contains("window.visualViewport.addEventListener('resize',onVisualViewportChange);"))
        XCTAssertTrue(html.contains("window.visualViewport.addEventListener('scroll',onVisualViewportChange);"))
        XCTAssertTrue(html.contains("if(!vkRaf)vkRaf=requestAnimationFrame(syncKeyboardInset);"))
        XCTAssertTrue(html.contains("if(Date.now()-_lastTouchDragAt<320)return;"))

        // 2. Real-time swipe-to-close + the phone's two screens (tabs, one tab) with the edge swipe back while keeping desktop docked sidebar untouched.
        XCTAssertTrue(html.contains(".nav-item.swiping>:is(.nav-row,.dw-row){transition:none!important;will-change:transform}"))
        XCTAssertTrue(html.contains("#nav-panel .nav-item.swiping>.nav-close{opacity:1;visibility:visible;pointer-events:none;transition:none}"))
        XCTAssertTrue(html.contains("function phScreen(list,opts){"))
        XCTAssertTrue(html.contains("phEdge.addEventListener('touchmove',function(e){"))
        XCTAssertTrue(html.contains("body.nav.desktop-workspace #nav-sheet{display:block;position:relative;inset:auto;z-index:20;overflow:hidden;visibility:visible;"))
        XCTAssertTrue(html.contains("#mobile-bar-keys button:active,#mobile-bar-keys button.pressed{"))
        XCTAssertTrue(html.contains("#mobile-bar-row button:active,#mobile-bar-row button.pressed{"))

        // 3. Execute real extracted JS: free 2D fixed-grid pan + touch inertia velocity & deceleration physics.
        let ctx = try XCTUnwrap(JSContext())
        var jsError: String?
        ctx.exceptionHandler = { _, exc in jsError = exc?.toString() }

        // Extract FugueTerminalSession script block (contains scrollFixedGrid)
        guard let sessionStart = html.range(of: "// ── Unified WebTerminal Session Core"),
              let sessionEnd = html.range(of: "window.FugueTerminalSession=FugueTerminalSession;", range: sessionStart.lowerBound..<html.endIndex) else {
            return XCTFail("Could not locate FugueTerminalSession block")
        }
        let sessionScript = String(html[sessionStart.lowerBound..<sessionEnd.upperBound])

        // Extract _wbTouchScrollPhysics literal
        guard let physStart = html.range(of: "var _wbTouchScrollPhysics={"),
              let physEnd = html.range(of: "window._wbTouchScrollPhysics=_wbTouchScrollPhysics;", range: physStart.lowerBound..<html.endIndex) else {
            return XCTFail("Could not locate _wbTouchScrollPhysics block")
        }
        let physScript = String(html[physStart.lowerBound..<physEnd.upperBound])

        ctx.evaluateScript("""
        var window = globalThis;
        var document = { visibilityState: 'visible' };
        function _wbLogError() {}
        function Terminal() { this.options = {}; this.cols = 80; this.rows = 24; this.onData = function(){}; }
        function TextDecoder() {}
        """)
        ctx.evaluateScript(sessionScript)
        ctx.evaluateScript(physScript)
        XCTAssertNil(jsError, "JS evaluation failed: \(jsError ?? "")")

        // Verify simultaneous 2D pan in fixed-grid mode
        let panResult = ctx.evaluateScript("""
        (function(){
          var host = { scrollLeft: 10, scrollTop: 20 };
          var s = Object.create(FugueTerminalSession.prototype);
          s.fixedSize = true;
          s.hostEl = host;
          var moved = s.scrollFixedGrid(14, 22);
          return { moved: moved, x: host.scrollLeft, y: host.scrollTop };
        })()
        """)
        XCTAssertEqual(panResult?.forProperty("moved")?.toBool(), true)
        XCTAssertEqual(panResult?.forProperty("x")?.toInt32(), 24, "Fixed-grid horizontal axis must pan simultaneously with vertical axis")
        XCTAssertEqual(panResult?.forProperty("y")?.toInt32(), 42, "Fixed-grid vertical axis must pan simultaneously with horizontal axis")

        // Verify release velocity & pause cutoff & exponential deceleration convergence
        let physResult = ctx.evaluateScript("""
        (function(){
          var P = window._wbTouchScrollPhysics;
          var flick = P.computeReleaseVelocity([
            { t: 100, dx: 0, dy: 24 },
            { t: 116, dx: 0, dy: 28 },
            { t: 132, dx: 0, dy: 30 }
          ], 140);
          var paused = P.computeReleaseVelocity([
            { t: 100, dx: 0, dy: 40 }
          ], 220);
          var localSteps = 0, localDist = 0, v = flick.vy;
          while (localSteps < 400) {
            var s = P.stepInertia(0, v, 16, false);
            localDist += s.dy; v = s.vy; localSteps++;
            if (s.done) break;
          }
          var tuiSteps = 0, tuiDist = 0, vt = flick.vy;
          while (tuiSteps < 400) {
            var st = P.stepInertia(0, vt, 16, true);
            tuiDist += st.dy; vt = st.vy; tuiSteps++;
            if (st.done) break;
          }
          return {
            flickVy: flick.vy,
            pausedVy: paused.vy,
            localSteps: localSteps,
            localDist: localDist,
            tuiSteps: tuiSteps,
            tuiDist: tuiDist
          };
        })()
        """)
        XCTAssertNil(jsError, "Physics evaluation failed: \(jsError ?? "")")
        XCTAssertGreaterThan(physResult?.forProperty("flickVy")?.toDouble() ?? 0, 1.5)
        XCTAssertEqual(physResult?.forProperty("pausedVy")?.toDouble() ?? -1, 0.0, "Pausing finger >80ms before liftoff must produce 0 velocity")
        let localSteps = physResult?.forProperty("localSteps")?.toInt32() ?? 0
        let tuiSteps = physResult?.forProperty("tuiSteps")?.toInt32() ?? 0
        XCTAssertGreaterThan(localSteps, 15, "Local inertia should glide smoothly across multiple frames")
        XCTAssertLessThan(localSteps, 200, "Local inertia must converge within a reasonable time")
        XCTAssertGreaterThan(tuiSteps, 5, "TUI inertia should coast gently")
        XCTAssertLessThan(tuiSteps, localSteps, "TUI inertia must settle tighter than local scrollback inertia")
    }

    /// Opens a WebSocket to `path` and collects the text and binary frames it receives.
    private final class WSProbe: @unchecked Sendable {
        let fd: Int32
        let texts = AtomicBox<[String]>([])
        let output = AtomicBox<String>("")
        let closeCode = AtomicBox<UInt16?>(nil)
        private let finished = DispatchSemaphore(value: 0)

        init?(port: UInt16, path: String) {
            let opened = AtomicBox<(fd: Int32, trailing: Data)?>(nil)
            let ready = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                opened.value = FeishuWebTerminalServerTests.openWebSocket(port: port, path: path)
                ready.signal()
            }
            while ready.wait(timeout: .now()) == .timedOut {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            guard let client = opened.value else { return nil }
            fd = client.fd
            // `connect` gives reads a 3 s timeout, which would end this reader the first time the
            // stream is quiet that long (a shell slow to start, say) and drop every later frame.
            // The reader runs until the server closes the socket or `close()` shuts it down.
            var noTimeout = timeval(tv_sec: 0, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &noTimeout, socklen_t(MemoryLayout<timeval>.size))
            let texts = texts, output = output, closeCode = closeCode, finished = finished
            DispatchQueue.global().async {
                defer { finished.signal() }
                var buffer = client.trailing
                while let (op, payload) = FeishuWebTerminalServerTests.readNextWSFrame(fd: client.fd, buffer: &buffer) {
                    if op == 0x1 {
                        texts.value.append(String(decoding: payload, as: UTF8.self))
                    } else if op == 0x2 {
                        output.value += String(decoding: payload, as: UTF8.self)
                    } else if op == 0x8 {
                        if payload.count >= 2 {
                            closeCode.value = (UInt16(payload[payload.startIndex]) << 8) | UInt16(payload[payload.startIndex + 1])
                        }
                        break
                    }
                }
            }
        }

        func send(_ object: [String: Any]) {
            guard let body = try? JSONSerialization.data(withJSONObject: object) else { return }
            FeishuWebTerminalServerTests.sendMaskedWSFrame(fd: fd, opcode: 0x1, payload: body)
        }

        /// Shuts the socket down and waits for the reader to finish before closing the descriptor.
        func close() {
            Darwin.shutdown(fd, SHUT_RDWR)
            while finished.wait(timeout: .now()) == .timedOut {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            Darwin.close(fd)
        }
    }

    @MainActor
    func testReadOnlyConnectionCannotWriteToThePTYThroughScroll() throws {
        _ = NSApplication.shared
        let originalShell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        let suite = TestDefaults.name("FugueWTReadOnlyScroll-" + UUID().uuidString)
        let defaults = TestDefaults.suite(suite)!
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        defer {
            model.closeAll()
            if let originalShell { setenv("SHELL", originalShell, 1) } else { unsetenv("SHELL") }
            defaults.removeTestSuite(named: suite)
        }
        let paneID = model.tabs[0].focused
        let pane = try XCTUnwrap(model.panes[paneID])
        let server = FeishuWebTerminalServer { [weak model] id in
            guard let model, !model.isClosed, let found = model.panes[id], !found.isClosed else { return nil }
            return (pane: found, title: "ReadOnlyScroll")
        }
        try server.start(bindAddress: "127.0.0.1")
        defer { server.stop() }

        func wsPath(writable: Bool) throws -> String {
            let link = try XCTUnwrap(server.issueLink(paneID: paneID, writable: writable))
            let parsed = try XCTUnwrap(URLComponents(string: link.url))
            return parsed.path + "/?" + (parsed.percentEncodedQuery ?? "")
        }
        let viewer = try XCTUnwrap(WSProbe(port: server.port, path: try wsPath(writable: false)))
        defer { viewer.close() }
        let writer = try XCTUnwrap(WSProbe(port: server.port, path: try wsPath(writable: true)))
        defer { writer.close() }
        XCTAssertTrue(pollUntil(timeout: 3.0) {
            viewer.texts.value.contains(FeishuWebTerminalServer.ControlMessage.writePermission(false).jsonText)
                && writer.texts.value.contains(FeishuWebTerminalServer.ControlMessage.writePermission(true).jsonText)
        })

        // A program on the alternate screen that takes input, as vim or less would. The tty echoes
        // every byte written to the PTY, so anything that reaches it shows up in the output stream.
        // The line is typed before the shell is ready, and on a busy machine `/bin/sh` has taken
        // over 4 s to start and run it.
        pane.send(Data("printf '\\033[?1049h'; cat -v\n".utf8))
        XCTAssertTrue(pollUntil(timeout: 10.0) { tc_terminal_alternate_screen(pane.engine) })

        // The read-only viewer sends wheel sequences and, for good measure, plain input.
        viewer.send(["type": "scroll", "data": "\u{1B}[<64;7;9M"])
        viewer.send(["type": "scroll", "data": "\u{1B}[<65;7;9M\u{1B}[<65;7;9M"])
        viewer.send(["type": "input", "data": "VIEWER_TYPED"])
        // The writable connection's wheel sequence is sent afterwards on purpose: once it has been
        // echoed, the viewer's earlier frames have certainly been handled.
        writer.send(["type": "scroll", "data": "\u{1B}[<65;8;3M"])
        XCTAssertTrue(
            pollUntil(timeout: 5.0) { writer.output.value.contains("<65;8;3M") },
            "A writable connection's wheel sequence must still reach the alternate-screen program; got \(writer.output.value.suffix(200).debugDescription)"
        )
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        for stream in [viewer.output.value, writer.output.value] {
            XCTAssertFalse(stream.contains("<64;7;9M"), "A read-only connection's scroll must not be written to the PTY")
            XCTAssertFalse(stream.contains("<65;7;9M"), "A read-only connection's scroll must not be written to the PTY")
            XCTAssertFalse(stream.contains("VIEWER_TYPED"), "A read-only connection's input must not be written to the PTY")
        }
        XCTAssertNil(viewer.closeCode.value, "Ignored messages do not disconnect the viewer")
    }

    @MainActor
    func testViewTokensArePerAudienceRevocableAndExpireWhileIdle() throws {
        _ = NSApplication.shared
        let originalShell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        let suite = TestDefaults.name("FugueWTViewAudience-" + UUID().uuidString)
        let defaults = TestDefaults.suite(suite)!
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        defer {
            model.closeAll()
            if let originalShell { setenv("SHELL", originalShell, 1) } else { unsetenv("SHELL") }
            defaults.removeTestSuite(named: suite)
        }
        let paneID = model.tabs[0].focused
        let server = FeishuWebTerminalServer { [weak model] id in
            guard let model, !model.isClosed, let found = model.panes[id], !found.isClosed else { return nil }
            return (pane: found, title: "ViewAudience")
        }
        // A short ping interval makes the periodic authorization check observable.
        server.webSocketPingInterval = 0.05
        server.webSocketLivenessTimeout = 30
        try server.start(bindAddress: "127.0.0.1")
        defer { server.stop() }

        func viewToken(_ link: FeishuWebTerminalLink) throws -> String {
            let items = try XCTUnwrap(URLComponents(string: link.url)?.queryItems)
            return try XCTUnwrap(items.first { $0.name == "viewToken" }?.value)
        }
        func probe(_ link: FeishuWebTerminalLink) throws -> WSProbe {
            let parsed = try XCTUnwrap(URLComponents(string: link.url))
            return try XCTUnwrap(WSProbe(port: server.port, path: parsed.path + "/?" + (parsed.percentEncodedQuery ?? "")))
        }
        func isValid(_ token: String) -> Bool {
            server.validateToken(token, paneID: paneID, requireWritable: false)
        }

        // 1. Each audience has its own token for the pane; asking again reuses it, never another's.
        let alice = FeishuWebTerminalViewAudience.collaborator(grantID: "topic:pane:ou_alice")
        let carol = FeishuWebTerminalViewAudience.collaborator(grantID: "topic:pane:ou_carol")
        let ownerLink = try XCTUnwrap(server.issueLink(paneID: paneID, writable: false))
        let aliceLink = try XCTUnwrap(server.issueLink(paneID: paneID, writable: false, audience: alice))
        let carolLink = try XCTUnwrap(server.issueLink(paneID: paneID, writable: false, audience: carol))
        let guestLink = try XCTUnwrap(server.issueLink(paneID: paneID, writable: false, audience: .guest))
        let tokens = try [ownerLink, aliceLink, carolLink, guestLink].map(viewToken)
        XCTAssertEqual(Set(tokens).count, 4, "Owner, each collaborator and guests must not share a view token")
        XCTAssertEqual(
            try viewToken(XCTUnwrap(server.issueLink(paneID: paneID, writable: false, audience: alice))),
            tokens[1]
        )
        XCTAssertEqual(try viewToken(XCTUnwrap(server.issueLink(paneID: paneID, writable: false))), tokens[0])
        XCTAssertTrue(tokens.allSatisfy(isValid))

        // A collaborator's link is capped to its grant: re-issuing sets the expiry instead of
        // sliding it forward to the 24-hour default.
        let capped = try XCTUnwrap(server.issueLink(paneID: paneID, writable: false, lifetime: 120, audience: carol))
        XCTAssertEqual(try viewToken(capped), tokens[2])
        XCTAssertLessThan(capped.expiresAt.timeIntervalSinceNow, 121)

        let ownerSocket = try probe(ownerLink)
        defer { ownerSocket.close() }
        let aliceSocket = try probe(aliceLink)
        defer { aliceSocket.close() }
        let carolSocket = try probe(carolLink)
        defer { carolSocket.close() }
        let guestSocket = try probe(guestLink)
        defer { guestSocket.close() }
        XCTAssertTrue(pollUntil(timeout: 3.0) { server.activeConnectionCount == 4 })

        // 2. Revoking one collaborator invalidates only that token and closes only that socket.
        server.revokeViewAccess([alice])
        XCTAssertTrue(pollUntil(timeout: 3.0) { aliceSocket.closeCode.value == 1008 })
        XCTAssertFalse(isValid(tokens[1]))
        XCTAssertTrue(isValid(tokens[0]) && isValid(tokens[2]) && isValid(tokens[3]))
        XCTAssertTrue(pollUntil(timeout: 3.0) { server.activeConnectionCount == 3 })

        // 3. Turning guest viewing off does the same for guests.
        server.revokeViewAccess([.guest])
        XCTAssertTrue(pollUntil(timeout: 3.0) { guestSocket.closeCode.value == 1008 })
        XCTAssertFalse(isValid(tokens[3]))
        XCTAssertTrue(isValid(tokens[0]) && isValid(tokens[2]))

        // 4. A read-only socket that never sends a frame is closed once its grant has expired.
        let dave = FeishuWebTerminalViewAudience.collaborator(grantID: "topic:pane:ou_dave")
        let shortLink = try XCTUnwrap(server.issueLink(paneID: paneID, writable: false, lifetime: 0.6, audience: dave))
        let shortSocket = try probe(shortLink)
        defer { shortSocket.close() }
        XCTAssertTrue(pollUntil(timeout: 3.0) {
            shortSocket.texts.value.contains(FeishuWebTerminalServer.ControlMessage.writePermission(false).jsonText)
        })
        XCTAssertNil(shortSocket.closeCode.value)
        XCTAssertTrue(
            pollUntil(timeout: 5.0) { shortSocket.closeCode.value == 1008 },
            "An idle read-only connection must be closed when its grant expires"
        )

        // The untouched audiences are still connected after several authorization checks.
        XCTAssertNil(ownerSocket.closeCode.value)
        XCTAssertNil(carolSocket.closeCode.value)
        XCTAssertTrue(pollUntil(timeout: 3.0) { server.activeConnectionCount == 2 })
    }
}
