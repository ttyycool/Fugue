import Darwin
import Foundation

/// A Unix socket in front of a scratch fugue-server's, for the settings parity harness
/// (`TerminalHostedSettingsParityTests`): every client of the harness (the Terminal's
/// `FugueServerClient`, the shared settings' `ServerSettingsStore`) connects here, and every frame
/// goes to the server and back unchanged, except the replies named in `overrides`.
///
/// A debug server in a scratch directory cannot be in some states the pages show: a bot connected
/// to Feishu, a relay with machines on it, a browser on the Web Shell. For those the shim rewrites
/// the server's reply on its way back, the same for both clients, so both pages still read one
/// source over the wire they use in the app.
final class SettingsParityServerShim: @unchecked Sendable {
    /// Rewrites the `result` of an RPC reply: the request's `params` and the server's result in,
    /// the result to deliver out.
    typealias Rewrite = @Sendable (_ params: [String: Any], _ result: [String: Any]) -> [String: Any]

    let socketPath: String
    private let upstreamPath: String
    private let lock = NSLock()
    private var listener: Int32 = -1
    private var connections: [Int32] = []
    private var rewrites: [String: Rewrite] = [:]
    private var stopped = false

    private static let headerLength = 12
    private static let rpcRequest: UInt8 = 0x01
    private static let rpcResponse: UInt8 = 0x81

    init(socketPath: String, upstreamPath: String) {
        self.socketPath = socketPath
        self.upstreamPath = upstreamPath
    }

    /// Replies of `method` are rewritten from now on; nil removes the rewrite.
    func rewrite(_ method: String, _ rewrite: Rewrite?) {
        lock.withLock { rewrites[method] = rewrite }
    }

    /// The fields of `fields` replace the server's in replies of `method`.
    func merge(_ method: String, _ fields: [String: Any]) {
        let data = (try? JSONSerialization.data(withJSONObject: fields)) ?? Data("{}".utf8)
        rewrite(method) { _, result in
            let fields = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any]) ?? [:]
            return result.merging(fields) { $1 }
        }
    }

    func start() throws {
        unlink(socketPath)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var address = Self.address(socketPath)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(fd, 16) == 0 else {
            close(fd)
            throw POSIXError(.EADDRINUSE)
        }
        lock.withLock { listener = fd }
        let thread = Thread { [weak self] in self?.acceptLoop(fd) }
        thread.name = "SettingsParityServerShim.accept"
        thread.start()
    }

    func stop() {
        let (fd, open): (Int32, [Int32]) = lock.withLock {
            stopped = true
            let all = connections
            connections = []
            let fd = listener
            listener = -1
            return (fd, all)
        }
        if fd >= 0 { shutdown(fd, SHUT_RDWR); close(fd) }
        for connection in open { shutdown(connection, SHUT_RDWR) }
        unlink(socketPath)
    }

    private static func address(_ path: String) -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        precondition(bytes.count < MemoryLayout.size(ofValue: address.sun_path), "socket path too long: \(path)")
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        return address
    }

    private func acceptLoop(_ fd: Int32) {
        while true {
            let client = accept(fd, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                return
            }
            let upstream = socket(AF_UNIX, SOCK_STREAM, 0)
            var address = Self.address(upstreamPath)
            let connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(upstream, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
            guard connected == 0 else {
                close(upstream)
                close(client)
                continue
            }
            for socket in [client, upstream] {
                var on: Int32 = 1
                setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            }
            let keep: Bool = lock.withLock {
                if stopped { return false }
                connections += [client, upstream]
                return true
            }
            guard keep else {
                close(client)
                close(upstream)
                return
            }
            let pair = Pair()
            let up = Thread { [weak self] in self?.pump(from: client, to: upstream, pair: pair, towardsServer: true) }
            let down = Thread { [weak self] in self?.pump(from: upstream, to: client, pair: pair, towardsServer: false) }
            up.name = "SettingsParityServerShim.up"
            down.name = "SettingsParityServerShim.down"
            up.start()
            down.start()
        }
    }

    /// The requests of one connection that still wait for their reply.
    private final class Pair: @unchecked Sendable {
        let lock = NSLock()
        var pending: [String: (method: String, params: [String: Any])] = [:]
        var closed = 0
    }

    private func pump(from source: Int32, to sink: Int32, pair: Pair, towardsServer: Bool) {
        var header = [UInt8](repeating: 0, count: Self.headerLength)
        while Self.readExact(source, &header, Self.headerLength) {
            let length = header.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self))) }
            var body = [UInt8](repeating: 0, count: length)
            if length > 0, !Self.readExact(source, &body, length) { break }
            if towardsServer, header[1] == Self.rpcRequest {
                if let request = (try? JSONSerialization.jsonObject(with: Data(body))) as? [String: Any],
                   let method = request["method"] as? String, let id = Self.id(request["id"]) {
                    let wanted = lock.withLock { rewrites[method] != nil }
                    if wanted {
                        pair.lock.withLock { pair.pending[id] = (method, request["params"] as? [String: Any] ?? [:]) }
                    }
                }
            } else if !towardsServer, header[1] == Self.rpcResponse {
                if let rewritten = rewritten(body, pair: pair) {
                    body = rewritten
                    var count = UInt32(body.count).littleEndian
                    withUnsafeBytes(of: &count) { raw in for index in 0..<4 { header[8 + index] = raw[index] } }
                }
            }
            guard Self.writeAll(sink, header), Self.writeAll(sink, body) else { break }
        }
        shutdown(source, SHUT_RDWR)
        shutdown(sink, SHUT_RDWR)
        // Each descriptor is closed once, after both directions stopped using it.
        let both = pair.lock.withLock { () -> Bool in
            pair.closed += 1
            return pair.closed == 2
        }
        if both {
            lock.withLock { connections.removeAll { $0 == source || $0 == sink } }
            close(source)
            close(sink)
        }
    }

    private func rewritten(_ body: [UInt8], pair: Pair) -> [UInt8]? {
        guard !pair.lock.withLock({ pair.pending.isEmpty }),
              var reply = (try? JSONSerialization.jsonObject(with: Data(body))) as? [String: Any],
              let id = Self.id(reply["id"]),
              let request = pair.lock.withLock({ pair.pending.removeValue(forKey: id) }),
              let rewrite = lock.withLock({ rewrites[request.method] }),
              reply["ok"] as? Bool == true else { return nil }
        reply["result"] = rewrite(request.params, reply["result"] as? [String: Any] ?? [:])
        guard let data = try? JSONSerialization.data(withJSONObject: reply) else { return nil }
        return [UInt8](data)
    }

    private static func id(_ value: Any?) -> String? {
        (value as? String) ?? (value as? NSNumber)?.stringValue
    }

    private static func readExact(_ fd: Int32, _ buffer: inout [UInt8], _ count: Int) -> Bool {
        var offset = 0
        while offset < count {
            let n = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!.advanced(by: offset), count - offset) }
            if n < 0, errno == EINTR { continue }
            if n <= 0 { return false }
            offset += n
        }
        return true
    }

    private static func writeAll(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
        var offset = 0
        while offset < bytes.count {
            let n = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!.advanced(by: offset), bytes.count - offset) }
            if n < 0, errno == EINTR { continue }
            if n <= 0 { return false }
            offset += n
        }
        return true
    }
}
