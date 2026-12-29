import Darwin
import Foundation

/// A connection to one fugue-server for the settings views: this Mac's server over its Unix
/// socket, or any server's `/v1/ws` (`http(s)://host:port[/t/<tunnel>]` with its token). It
/// speaks the server's 12-byte framed protocol (`fugue-protocol/src/frame.rs`) and only uses RPC
/// requests, RPC responses and events.
public final class ServerSettingsSocketClient: ServerSettingsTransport, @unchecked Sendable {
    public enum Endpoint: Equatable, Sendable {
        /// This machine's server socket (`/tmp/fugue-<uid>/server.sock`).
        case unixSocket(String)
        /// A server's web address and token: `/v1/ws` is appended.
        case webSocket(url: String, token: String)
    }

    public let endpoint: Endpoint
    public var isLocal: Bool { if case .unixSocket = endpoint { return true } else { return false } }

    private enum Kind: UInt8 { case rpcRequest = 0x01, rpcResponse = 0x81, event = 0x82 }
    private static let headerLength = 12
    private static let maxPayload = 32 * 1024 * 1024

    private let lock = NSLock()
    private var fd: Int32 = -1
    private var wsSession: URLSession?
    private var wsTask: URLSessionWebSocketTask?
    private var connected = false
    private var nextID = 1
    private var pending: [String: CheckedContinuation<Data, Error>] = [:]
    private var eventHandler: (@Sendable (String, Data) -> Void)?
    private var disconnectHandler: (@Sendable () -> Void)?

    public init(endpoint: Endpoint) {
        self.endpoint = endpoint
    }

    deinit { close() }

    public var isConnected: Bool { lock.withLock { connected } }

    public func setEventHandler(_ handler: @escaping @Sendable (String, Data) -> Void) {
        lock.withLock { eventHandler = handler }
    }

    public func setDisconnectHandler(_ handler: @escaping @Sendable () -> Void) {
        lock.withLock { disconnectHandler = handler }
    }

    public func connect() async throws {
        if isConnected { return }
        switch endpoint {
        case .unixSocket(let path):
            try connectUnix(path)
        case .webSocket(let url, let token):
            try connectWebSocket(url, token: token)
            _ = try await call("server.version", params: [:], timeout: 8)
        }
    }

    // MARK: Unix socket

    private func connectUnix(_ path: String) throws {
        let sock = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard sock >= 0 else { throw ServerSettingsError.notConnected }
        var nosig: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            Darwin.close(sock)
            throw ServerSettingsError.notConnected
        }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(sock, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            Darwin.close(sock)
            throw ServerSettingsError.notConnected
        }
        lock.withLock {
            fd = sock
            connected = true
        }
        let thread = Thread { [weak self] in self?.readLoop(sock) }
        thread.name = "FugueServerSettings.reader"
        thread.start()
    }

    private func readLoop(_ sock: Int32) {
        var header = [UInt8](repeating: 0, count: Self.headerLength)
        while true {
            let more = autoreleasepool { () -> Bool in
                guard Self.readExact(sock, &header, Self.headerLength) else { return false }
                let length = header.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self))) }
                guard length <= Self.maxPayload else { return false }
                var body = [UInt8](repeating: 0, count: length)
                if length > 0, !Self.readExact(sock, &body, length) { return false }
                handle(kind: header[1], payload: Data(body))
                return true
            }
            if !more { break }
        }
        dropped()
    }

    private static func readExact(_ sock: Int32, _ buffer: inout [UInt8], _ count: Int) -> Bool {
        var offset = 0
        while offset < count {
            let n = buffer.withUnsafeMutableBytes { Darwin.read(sock, $0.baseAddress!.advanced(by: offset), count - offset) }
            if n < 0, errno == EINTR { continue }
            if n <= 0 { return false }
            offset += n
        }
        return true
    }

    // MARK: WebSocket

    /// `http(s)://host:port[/prefix]` (or `ws(s)://`) as `ws(s)://…/v1/ws?token=…`.
    static func webSocketURL(_ raw: String, token: String) -> URL? {
        var base = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        if base.lowercased().hasPrefix("http://") { base = "ws://" + base.dropFirst(7) }
        if base.lowercased().hasPrefix("https://") { base = "wss://" + base.dropFirst(8) }
        if !base.lowercased().hasPrefix("ws://") && !base.lowercased().hasPrefix("wss://") { base = "ws://" + base }
        guard var components = URLComponents(string: base) else { return nil }
        // A pasted page address keeps its tunnel prefix but not the page or its query.
        var path = components.path
        for page in ["/mobile", "/v1/ws"] where path.hasSuffix(page) { path.removeLast(page.count) }
        components.path = path + "/v1/ws"
        let pasted = components.queryItems?.first { $0.name == "token" }?.value ?? ""
        let chosen = token.isEmpty ? pasted : token
        components.queryItems = chosen.isEmpty ? nil : [URLQueryItem(name: "token", value: chosen)]
        return components.url
    }

    private func connectWebSocket(_ raw: String, token: String) throws {
        guard let url = Self.webSocketURL(raw, token: token) else { throw ServerSettingsError.notConnected }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 8
        let session = URLSession(configuration: configuration)
        var request = URLRequest(url: url)
        if !token.isEmpty { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = Self.maxPayload
        task.resume()
        lock.withLock {
            wsSession = session
            wsTask = task
            connected = true
        }
        receive(task)
    }

    private func receive(_ task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(.data(let data)):
                if data.count >= Self.headerLength {
                    let length = data.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self))) }
                    if data.count >= Self.headerLength + length {
                        let start = data.startIndex
                        self.handle(kind: data[start + 1], payload: data.subdata(in: (start + Self.headerLength)..<(start + Self.headerLength + length)))
                    }
                }
                self.receive(task)
            case .success:
                self.receive(task)
            case .failure:
                self.dropped()
            }
        }
    }

    // MARK: Frames

    private func handle(kind: UInt8, payload: Data) {
        switch Kind(rawValue: kind) {
        case .rpcResponse:
            guard let reply = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any] else { return }
            let id = (reply["id"] as? String) ?? (reply["id"] as? NSNumber)?.stringValue ?? ""
            guard let continuation = lock.withLock({ pending.removeValue(forKey: id) }) else { return }
            if (reply["ok"] as? Bool) == true {
                let result = reply["result"]
                if let result, result is [String: Any] || result is [Any],
                   let data = try? JSONSerialization.data(withJSONObject: result) {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(returning: Data("{}".utf8))
                }
            } else {
                let message = (reply["error"] as? String) ?? "RPC failed"
                continuation.resume(throwing: ServerSettingsError.server(message))
            }
        case .event:
            guard let event = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
                  let name = event["event"] as? String else { return }
            let body = event["payload"].flatMap { value -> Data? in
                guard value is [String: Any] || value is [Any] else { return nil }
                return try? JSONSerialization.data(withJSONObject: value)
            } ?? Data("{}".utf8)
            lock.withLock { eventHandler }?(name, body)
        default:
            break
        }
    }

    private func send(_ payload: Data) -> Bool {
        var frame = Data(capacity: Self.headerLength + payload.count)
        frame.append(1)
        frame.append(Kind.rpcRequest.rawValue)
        frame.append(contentsOf: [0, 0, 0, 0, 0, 0])
        var length = UInt32(payload.count).littleEndian
        withUnsafeBytes(of: &length) { frame.append(contentsOf: $0) }
        frame.append(payload)
        let (sock, task) = lock.withLock { (fd, wsTask) }
        if sock >= 0 {
            return frame.withUnsafeBytes { raw -> Bool in
                var written = 0
                while written < frame.count {
                    let n = Darwin.write(sock, raw.baseAddress!.advanced(by: written), frame.count - written)
                    if n < 0, errno == EINTR { continue }
                    if n <= 0 { return false }
                    written += n
                }
                return true
            }
        }
        if let task {
            task.send(.data(frame)) { _ in }
            return true
        }
        return false
    }

    public func call(_ method: String, params: [String: Any] = [:], timeout: TimeInterval = 10) async throws -> Data {
        guard isConnected else { throw ServerSettingsError.notConnected }
        let id: String = lock.withLock {
            defer { nextID += 1 }
            return "s\(nextID)"
        }
        let body = try JSONSerialization.data(withJSONObject: ["id": id, "method": method, "params": params])
        let timer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0.1, timeout) * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.lock.withLock { self.pending.removeValue(forKey: id) }?.resume(throwing: ServerSettingsError.timedOut(method))
        }
        defer { timer.cancel() }
        return try await withCheckedThrowingContinuation { continuation in
            lock.withLock { pending[id] = continuation }
            if !send(body) {
                lock.withLock { pending.removeValue(forKey: id) }?.resume(throwing: ServerSettingsError.notConnected)
            }
        }
    }

    private func dropped() {
        let (waiters, handler, wasConnected): ([CheckedContinuation<Data, Error>], (@Sendable () -> Void)?, Bool) = lock.withLock {
            let was = connected
            connected = false
            if fd >= 0 { Darwin.close(fd); fd = -1 }
            wsTask = nil
            wsSession?.invalidateAndCancel()
            wsSession = nil
            let all = Array(pending.values)
            pending.removeAll()
            return (all, disconnectHandler, was)
        }
        waiters.forEach { $0.resume(throwing: ServerSettingsError.notConnected) }
        if wasConnected { handler?() }
    }

    public func close() {
        let (waiters, task): ([CheckedContinuation<Data, Error>], URLSessionWebSocketTask?) = lock.withLock {
            connected = false
            if fd >= 0 { Darwin.shutdown(fd, SHUT_RDWR); Darwin.close(fd); fd = -1 }
            let task = wsTask
            wsTask = nil
            wsSession?.invalidateAndCancel()
            wsSession = nil
            let all = Array(pending.values)
            pending.removeAll()
            return (all, task)
        }
        task?.cancel(with: .normalClosure, reason: nil)
        waiters.forEach { $0.resume(throwing: ServerSettingsError.notConnected) }
    }
}
