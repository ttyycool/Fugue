import Darwin
import Foundation

/// Tests only: one JSON-line request to `MockLocalControlServer`'s control socket (the op records
/// the mock keeps, as a terminal app's socket answers them). Deck itself never talks to such a
/// socket: it reaches every terminal through a fugue-server.
enum MockControlSocketClient {
    struct Failure: Error { var message: String }

    @discardableResult
    static func request(_ payload: [String: Any], socketPath: String) throws -> [String: Any] {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure(message: "socket") }
        defer { Darwin.close(fd) }
        var tv = timeval(tv_sec: 3, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let path = Array(socketPath.utf8CString)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, b) in path.enumerated() where i < buf.count { buf[i] = UInt8(bitPattern: b) }
        }
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else { throw Failure(message: "connect \(socketPath)") }
        var data = try JSONSerialization.data(withJSONObject: payload)
        data.append(0x0A)
        _ = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, data.count) }
        var reply = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        while !reply.contains(0x0A) {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            reply.append(chunk, count: n)
        }
        let line = reply.firstIndex(of: 0x0A).map { reply.prefix(upTo: $0) } ?? reply
        guard let object = try JSONSerialization.jsonObject(with: line) as? [String: Any] else {
            throw Failure(message: "not JSON")
        }
        guard object["ok"] as? Bool == true else { throw Failure(message: (object["error"] as? String) ?? "failed") }
        return object
    }

    static func send(socketPath: String, blockID: String, text: String) throws {
        try request(["op": "send", "block": blockID, "text": text], socketPath: socketPath)
    }
}
