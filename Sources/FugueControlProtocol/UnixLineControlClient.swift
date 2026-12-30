import Darwin
import Foundation
import FugueConfigurationValue

/// Pure-Darwin/Foundation Unix domain socket line client for Fugue's local control protocol.
/// Enforces private directory/socket ownership, same-user peer verification via `getpeereid`,
/// checked `fcntl` flags, `EINTR`-safe bounded reads and writes, and streaming event subscriptions.
public enum UnixLineControlClient: Sendable {
    public static let maximumRequest = 1_048_576
    public static let maximumResponse = 8_388_608

    public static var directory: String {
        "/tmp/fugue-" + String(getuid())
    }

    public static func filePath(_ value: String) throws -> String {
        let path: String
        if value.hasPrefix("unix:") {
            guard let components = URLComponents(string: value),
                  components.scheme == "unix",
                  components.host == nil || components.host == "",
                  components.user == nil,
                  components.password == nil,
                  components.port == nil,
                  components.query == nil,
                  components.fragment == nil else {
                throw LocalControlFailure("Use a local unix:///absolute/path endpoint", code: .badRequest)
            }
            path = components.path
        } else {
            path = value
        }
        guard path.hasPrefix("/"), !path.contains("\0") else {
            throw LocalControlFailure("Use an absolute socket path or unix:///absolute/path endpoint", code: .badRequest)
        }
        return path
    }

    public static func address(_ path: String) throws -> sockaddr_un {
        var value = sockaddr_un()
        value.sun_family = sa_family_t(AF_UNIX)
        value.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = path.utf8CString
        guard !path.contains("\0"), bytes.count <= MemoryLayout.size(ofValue: value.sun_path) else {
            throw LocalControlFailure("The control socket path is too long", code: .badRequest)
        }
        withUnsafeMutableBytes(of: &value.sun_path) {
            $0.copyBytes(from: bytes.map { UInt8(bitPattern: $0) })
        }
        return value
    }

    public static func owned(_ path: String, type: mode_t, privateMode: Bool = true) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else { return false }
        return info.st_uid == getuid()
            && (info.st_mode & S_IFMT) == type
            && (!privateMode || (info.st_mode & 0o077) == 0)
    }

    public static func checkParent(_ path: String) throws {
        guard owned(URL(fileURLWithPath: path).deletingLastPathComponent().path, type: S_IFDIR) else {
            throw LocalControlFailure("The control socket needs a private directory owned by this user", code: .permissionDenied)
        }
    }

    public static func configure(_ fd: Int32, timeoutSeconds: Int = 3) {
        configure(fd, timeoutMilliseconds: max(1, timeoutSeconds) * 1000)
    }

    public static func configure(_ fd: Int32, timeoutMilliseconds: Int) {
        configureSocket(fd, timeoutMilliseconds: max(100, timeoutMilliseconds))
    }

    private static func configureSocket(_ fd: Int32, timeoutMilliseconds: Int) {
        let fdFlags = fcntl(fd, F_GETFD)
        if fdFlags >= 0 {
            _ = fcntl(fd, F_SETFD, fdFlags | FD_CLOEXEC)
        } else {
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        }
        let clampedMS = max(1, timeoutMilliseconds)
        var timeout = timeval(
            tv_sec: clampedMS / 1000,
            tv_usec: __darwin_suseconds_t((clampedMS % 1000) * 1000)
        )
        var enabled: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout.size(ofValue: enabled)))
    }

    @discardableResult
    public static func setNonBlocking(_ fd: Int32, enabled: Bool) -> Bool {
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0 else { return false }
        let updated = enabled ? (flags | O_NONBLOCK) : (flags & ~O_NONBLOCK)
        return fcntl(fd, F_SETFL, updated) == 0
    }

    public static func verifyPeerSameUser(_ fd: Int32) -> Bool {
        var uid: uid_t = 0
        var gid: gid_t = 0
        return getpeereid(fd, &uid, &gid) == 0 && uid == getuid()
    }

    public static func writeAll(_ data: Data, to fd: Int32) throws {
        guard !data.isEmpty else { return }
        try data.withUnsafeBytes { buffer in
            guard let baseAddress = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(fd, baseAddress.advanced(by: offset), buffer.count - offset)
                if count > 0 {
                    offset += count
                } else if count < 0 && errno == EINTR {
                    continue
                } else {
                    throw LocalControlFailure("The Fugue connection ended while writing")
                }
            }
        }
    }

    public static func readLine(_ fd: Int32, maximum: Int) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count <= maximum {
            let count = Darwin.read(fd, &buffer, min(buffer.count, maximum + 1 - data.count))
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else {
                throw LocalControlFailure("Fugue did not reply before the connection deadline", code: .timeout)
            }
            data.append(buffer, count: count)
            if let end = data.firstIndex(of: 10) {
                guard end <= maximum else { break }
                return Data(data[..<end])
            }
        }
        throw LocalControlFailure("The control message is too large", code: .protocolError)
    }

    private static func connectEINTR(_ fd: Int32, address: inout sockaddr_un, timeoutMilliseconds: Int) -> Bool {
        let rc = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if rc == 0 { return true }
        if errno == EISCONN { return true }
        guard errno == EINTR else { return false }
        while true {
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let ready = poll(&pfd, 1, Int32(min(3000, max(1, timeoutMilliseconds))))
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0 else { return false }
            var soError: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &len) == 0 else { return false }
            return soError == 0
        }
    }

    /// Connects, verifies the peer UID, and sends one bounded request line. Caller owns the returned fd.
    public static func connectAndSend(_ request: LocalControlRequest, path: String, timeoutSeconds: Int = 3) throws -> Int32 {
        try connectAndSend(request, path: path, timeoutMilliseconds: max(1, timeoutSeconds) * 1000)
    }

    public static func connectAndSend(_ request: LocalControlRequest, path: String, timeoutMilliseconds: Int) throws -> Int32 {
        let effective = max(timeoutMilliseconds, request.waitsForFeishu ? 30_000 : 100)
        return try connectAndSendWithin(request, path: path, timeoutMilliseconds: effective)
    }

    private static func connectAndSendWithin(_ request: LocalControlRequest, path: String, timeoutMilliseconds: Int) throws -> Int32 {
        let resolvedPath = try filePath(path)
        try checkParent(resolvedPath)
        guard owned(resolvedPath, type: S_IFSOCK) else {
            throw LocalControlFailure("Fugue is not running at this socket", code: .notFound)
        }
        var addr = try address(resolvedPath)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw LocalControlFailure("Cannot open a local connection")
        }
        var success = false
        defer { if !success { Darwin.close(fd) } }
        configureSocket(fd, timeoutMilliseconds: timeoutMilliseconds)
        guard connectEINTR(fd, address: &addr, timeoutMilliseconds: timeoutMilliseconds) else {
            throw LocalControlFailure("Fugue is not running at this socket", code: .notFound)
        }
        guard verifyPeerSameUser(fd) else {
            throw LocalControlFailure("The control connection belongs to another user", code: .permissionDenied)
        }
        var bytes = try JSONEncoder().encode(request)
        guard bytes.count <= maximumRequest else {
            throw LocalControlFailure("The request is too large", code: .badRequest)
        }
        bytes.append(10)
        try writeAll(bytes, to: fd)
        success = true
        return fd
    }

    public static func parseResponse(_ data: Data) throws -> [String: Any] {
        guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              value["protocol"] as? Int == ControlProtocolConstants.protocolVersion else {
            throw LocalControlFailure("Unsupported Fugue control response", code: .protocolError)
        }
        guard value["ok"] as? Bool == true else {
            let details: [String: ConfigurationValue]?
            if let envelope = try? JSONDecoder().decode(ControlResponseEnvelope.self, from: data),
               !envelope.fields.isEmpty {
                details = envelope.fields
            } else {
                details = nil
            }
            throw LocalControlFailure(
                value["error"] as? String ?? "Fugue rejected the command",
                details: details
            )
        }
        return value
    }

    public static func exchange(_ request: LocalControlRequest, path: String) throws -> [String: Any] {
        let timeoutMS = request.waitsForFeishu ? 30_000 : 3_000
        return try exchange(request, path: path, timeoutMilliseconds: timeoutMS)
    }

    public static func exchange(
        _ request: LocalControlRequest,
        path: String,
        timeoutMilliseconds: Int
    ) throws -> [String: Any] {
        let fd = try connectAndSend(request, path: path, timeoutMilliseconds: timeoutMilliseconds)
        defer { Darwin.close(fd) }
        return try parseResponse(readLine(fd, maximum: maximumResponse))
    }

    /// Status polling has its own budget, even when the initial Feishu request allows 30 seconds.
    static func exchangeWithin(_ request: LocalControlRequest, path: String, timeoutMilliseconds: Int) throws -> [String: Any] {
        let fd = try connectAndSendWithin(request, path: path, timeoutMilliseconds: timeoutMilliseconds)
        defer { Darwin.close(fd) }
        return try parseResponse(readLine(fd, maximum: maximumResponse))
    }

    /// Opens an `events` stream. The first line acknowledges it; later lines are NDJSON events.
    public static func openStream(_ request: LocalControlRequest, path: String) throws -> (LocalControlLineReader, [String: Any]) {
        let fd = try connectAndSend(request, path: path)
        let reader = LocalControlLineReader(fd)
        guard let first = try reader.next(timeout: 10) else {
            reader.close()
            throw LocalControlFailure("Fugue did not reply before the connection deadline", code: .timeout)
        }
        do {
            return (reader, try parseResponse(first))
        } catch {
            reader.close()
            throw error
        }
    }

    /// fugue-server's control socket refusing a command only the app serves.
    public static func isServerOnlyRefusal(_ failure: LocalControlFailure) -> Bool {
        failure.message.hasPrefix("unsupported op on server")
    }

    /// The running app's own control socket when `excluded` (the socket FUGUE_SOCKET named) is
    /// another one, such as fugue-server's; nil when discovery finds no other.
    public static func discoverApp(excluding excluded: String, environment: [String: String]) -> String? {
        var withoutSocket = environment
        withoutSocket.removeValue(forKey: ControlProtocolConstants.socketEnvKey)
        guard let found = try? discover(environment: withoutSocket),
              URL(fileURLWithPath: found).standardizedFileURL != URL(fileURLWithPath: excluded).standardizedFileURL else {
            return nil
        }
        return found
    }

    public static func discover(environment: [String: String]) throws -> String {
        if let inherited = environment[ControlProtocolConstants.socketEnvKey], !inherited.isEmpty {
            return inherited
        }
        if let rawState = environment[ControlProtocolConstants.stateDirEnvKey], !rawState.isEmpty {
            let dir = try FugueStateDirectory.resolve(rawPath: rawState, create: false)
            return dir.appendingPathComponent("control.sock").path
        }
        guard owned(directory, type: S_IFDIR) else {
            throw LocalControlFailure("No running Fugue app; open Fugue first", code: .notFound)
        }
        let files = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        let candidates = files.filter { $0.hasSuffix(".json") }.compactMap { name -> String? in
            let path = directory + "/" + name
            guard owned(path, type: S_IFREG),
                  let data = FileManager.default.contents(atPath: path),
                  let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let pid = record["pid"] as? Int32, pid > 0, kill(pid, 0) == 0,
                  let socket = record["socket"] as? String,
                  socket == directory + "/" + String(pid) + ".sock",
                  owned(socket, type: S_IFSOCK) else {
                return nil
            }
            return socket
        }
        if candidates.count == 1, let socket = candidates.first { return socket }
        // No Fugue app, but `fugue-server` runs: its control socket speaks the same protocol.
        let serverControl = directory + "/control.sock"
        if candidates.isEmpty, owned(serverControl, type: S_IFSOCK) { return serverControl }
        throw LocalControlFailure(
            candidates.isEmpty
                ? "No running Fugue app or server; open Fugue first"
                : "Several Fugue apps are running; pass --socket or run the command inside the intended terminal"
        )
    }
}

/// Reads newline-delimited messages from a stream connection, keeping any
/// bytes past the current line for the next call.
public final class LocalControlLineReader: @unchecked Sendable {
    public let fd: Int32
    private var buffer = Data()
    private let lock = NSLock()
    private var closed = false

    public init(_ fd: Int32) {
        self.fd = fd
        var none = timeval(tv_sec: 0, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &none, socklen_t(MemoryLayout.size(ofValue: none)))
    }

    deinit {
        close()
    }

    /// Returns the next line, or nil when `timeout` seconds pass first. Throws when the connection ends.
    public func next(timeout: Double?) throws -> Data? {
        let deadline = timeout.map { Date().addingTimeInterval($0) }
        while true {
            if let end = buffer.firstIndex(of: 10) {
                let line = Data(buffer[buffer.startIndex..<end])
                buffer = Data(buffer[buffer.index(after: end)...])
                return line
            }
            guard buffer.count <= UnixLineControlClient.maximumResponse else {
                throw LocalControlFailure("The control message is too large", code: .protocolError)
            }
            var wait: Int32 = -1
            if let deadline {
                let remaining = deadline.timeIntervalSinceNow
                if remaining <= 0 { return nil }
                wait = Int32(min(remaining * 1000 + 1, Double(Int32.max)))
            }
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, wait)
            if ready < 0 {
                if errno == EINTR { continue }
                throw LocalControlFailure("The Fugue connection failed")
            }
            if ready == 0 { return nil }
            var bytes = [UInt8](repeating: 0, count: 65536)
            let count = Darwin.read(fd, &bytes, bytes.count)
            if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard count > 0 else {
                throw LocalControlFailure("The Fugue connection ended")
            }
            buffer.append(bytes, count: count)
        }
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        if !closed {
            closed = true
            Darwin.close(fd)
        }
    }

    /// Wakes a thread blocked in `next` without releasing the descriptor; that thread closes it.
    public func shutdown() {
        lock.lock()
        defer { lock.unlock() }
        if !closed {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
        }
    }
}

/// Backward-compatible facade forwarding to `UnixLineControlClient`.
public enum LocalControlSocket: Sendable {
    public static let maximumRequest = UnixLineControlClient.maximumRequest
    public static let maximumResponse = UnixLineControlClient.maximumResponse
    public static var directory: String { UnixLineControlClient.directory }

    public static func filePath(_ value: String) throws -> String {
        try UnixLineControlClient.filePath(value)
    }

    public static func address(_ path: String) throws -> sockaddr_un {
        try UnixLineControlClient.address(path)
    }

    public static func owned(_ path: String, type: mode_t, privateMode: Bool = true) -> Bool {
        UnixLineControlClient.owned(path, type: type, privateMode: privateMode)
    }

    public static func checkParent(_ path: String) throws {
        try UnixLineControlClient.checkParent(path)
    }

    public static func configure(_ fd: Int32) {
        UnixLineControlClient.configure(fd)
    }

    public static func write(_ data: Data, to fd: Int32) throws {
        try UnixLineControlClient.writeAll(data, to: fd)
    }

    public static func read(_ fd: Int32, maximum: Int) throws -> Data {
        try UnixLineControlClient.readLine(fd, maximum: maximum)
    }

    public static func response(_ data: Data) throws -> [String: Any] {
        try UnixLineControlClient.parseResponse(data)
    }

    public static func exchange(_ request: LocalControlRequest, path: String) throws -> [String: Any] {
        try UnixLineControlClient.exchange(request, path: path)
    }

    public static func openStream(_ request: LocalControlRequest, path: String) throws -> (LocalControlLineReader, [String: Any]) {
        try UnixLineControlClient.openStream(request, path: path)
    }

    public static func discover(environment: [String: String]) throws -> String {
        try UnixLineControlClient.discover(environment: environment)
    }
}
