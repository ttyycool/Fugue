import Foundation

/// Takes `fugue open URL` from the terminals while Deck runs: a Unix socket at
/// `/tmp/fugue-<uid>/deck.sock`, one JSON line in (`{"op":"open_url","url":…}`), one out
/// (`{"ok":true,"shown":…}` or `{"ok":false,"error":…}`; `shown` is false when the page waits in
/// a conversation that is not on screen). The command opens the default browser itself when
/// nothing listens or the answer is no, so Deck answers yes only once it has the page.
public final class DeckOpenURLListener: @unchecked Sendable {
    public struct Request: Equatable, Sendable {
        public var url: URL
        public var id: String?
        public var blockID: String?
        public var sessionID: String?
    }

    public typealias Handler = @Sendable (Request) async -> Result<Bool, DeckOpenURLError>
    public typealias BrowserHandler = @Sendable (Data) async -> Data

    public let path: String
    private let handler: Handler
    private let browserHandler: BrowserHandler?
    private let queue = DispatchQueue(label: "fugue.deck.open-url", qos: .userInitiated)
    private var listenFD: Int32 = -1
    private var socketInode: ino_t = 0
    private let lock = NSLock()

    public static var defaultPath: String {
        deckDefaultRuntimeDirectory() + "/deck.sock"
    }

    public init(
        path: String = DeckOpenURLListener.defaultPath,
        browserHandler: BrowserHandler? = nil,
        handler: @escaping Handler
    ) {
        self.path = path
        self.browserHandler = browserHandler
        self.handler = handler
    }

    /// Starts listening; false when another Deck already answers there or the socket cannot be
    /// made.
    @discardableResult
    public func start() -> Bool {
        let dir = (path as NSString).deletingLastPathComponent
        if !FileManager.default.fileExists(atPath: dir) {
            mkdir(dir, 0o700)
        }
        var dirInfo = stat()
        guard lstat(dir, &dirInfo) == 0, dirInfo.st_uid == getuid(), (dirInfo.st_mode & S_IFMT) == S_IFDIR else { return false }
        // A socket left by a Deck that quit is taken over; a live one is left alone.
        if Self.answers(path) { return false }
        unlink(path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        guard var address = Self.address(path) else { close(fd); return false }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, chmod(path, 0o600) == 0, listen(fd, 8) == 0 else {
            close(fd)
            return false
        }
        var info = stat()
        lstat(path, &info)
        lock.lock()
        listenFD = fd
        socketInode = info.st_ino
        lock.unlock()
        queue.async { [weak self] in self?.acceptLoop(fd) }
        return true
    }

    /// Stops listening and removes the socket if it is still the one this listener made.
    public func stop() {
        lock.lock()
        let fd = listenFD
        let inode = socketInode
        listenFD = -1
        lock.unlock()
        guard fd >= 0 else { return }
        var info = stat()
        if lstat(path, &info) == 0, info.st_ino == inode { unlink(path) }
        shutdown(fd, SHUT_RDWR)
        close(fd)
    }

    deinit { stop() }

    private func acceptLoop(_ fd: Int32) {
        while true {
            let client = accept(fd, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                return
            }
            var noSigpipe: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigpipe, socklen_t(MemoryLayout<Int32>.size))
            var tv = timeval(tv_sec: 5, tv_usec: 0)
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            let handler = self.handler
            let browserHandler = self.browserHandler
            Task.detached {
                let line = Self.readLine(client)
                let replyData: Data
                if let line,
                   let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                   obj["op"] as? String == "browser" {
                    if let browserHandler {
                        replyData = await browserHandler(line)
                    } else {
                        replyData = (try? JSONSerialization.data(
                            withJSONObject: ["ok": false, "error": "browser automation is not enabled"],
                            options: [.sortedKeys]
                        )) ?? Data("{\"ok\":false}\n".utf8)
                    }
                } else {
                    let reply: [String: Any]
                    switch Self.parse(line) {
                    case .failure(let error):
                        reply = ["ok": false, "error": error.message]
                    case .success(let request):
                        switch await handler(request) {
                        case .success(let shown): reply = ["ok": true, "shown": shown]
                        case .failure(let error): reply = ["ok": false, "error": error.message]
                        }
                    }
                    replyData = (try? JSONSerialization.data(withJSONObject: reply, options: [.sortedKeys])) ?? Data("{\"ok\":false}".utf8)
                }
                var framed = replyData
                if framed.last != 0x0A { framed.append(0x0A) }
                _ = framed.withUnsafeBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return 0 }
                    var sent = 0
                    while sent < raw.count {
                        let n = write(client, base + sent, raw.count - sent)
                        if n <= 0 { break }
                        sent += n
                    }
                    return sent
                }
                close(client)
            }
        }
    }

    static func parse(_ line: Data?) -> Result<Request, DeckOpenURLError> {
        guard let line, let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
            return .failure(DeckOpenURLError("unreadable request"))
        }
        guard object["op"] as? String == "open_url" else { return .failure(DeckOpenURLError("unknown op")) }
        guard let raw = object["url"] as? String, let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(), ["http", "https", "file"].contains(scheme) else {
            return .failure(DeckOpenURLError("not an http, https or file URL"))
        }
        return .success(Request(
            url: url,
            id: (object["id"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            blockID: object["block_id"] as? String,
            sessionID: object["session_id"] as? String
        ))
    }

    private static func readLine(_ fd: Int32) -> Data? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count < 65_536 {
            let n = read(fd, &buffer, buffer.count)
            guard n > 0 else { break }
            data.append(contentsOf: buffer[0..<n])
            if let newline = data.firstIndex(of: 0x0A) { return data.prefix(upTo: newline) }
        }
        return data.isEmpty ? nil : data
    }

    private static func address(_ path: String) -> sockaddr_un? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        return address
    }

    /// Whether something accepts connections at `path`.
    private static func answers(_ path: String) -> Bool {
        guard var address = address(path) else { return false }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        return result == 0
    }
}

public struct DeckOpenURLError: Error, Equatable, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
}
