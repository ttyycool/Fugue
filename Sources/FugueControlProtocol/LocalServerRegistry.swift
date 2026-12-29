import Darwin
import Foundation

/// The saved remote hosts this Mac's `fugue-server` keeps (`remote_hosts.v1`), read by the
/// `fugue` CLI for `--host NAME` and `fugue remote …`. One short connection to the server's
/// socket per call, speaking its 12-byte framed RPC.
///
/// The socket: `FUGUE_SERVER_SOCKET` (set in the server's terminals; `none` turns the lookup
/// off), else `/tmp/fugue-<uid>/server.sock`, else `~/.local/state/fugue/server.sock`. Tests
/// never fall back to a default socket: they would reach the user's own server.
public enum LocalServerRegistry {
    public struct SavedHost: Equatable, Sendable {
        public var id: String
        /// The name `--host` takes (`cli_name`).
        public var cliName: String
        public var name: String
        public var address: String
        public var kind: String
        public var token: String
        public var hasToken: Bool
    }

    public static func socketPath(environment: [String: String]) -> String? {
        if let explicit = environment["FUGUE_SERVER_SOCKET"], !explicit.isEmpty {
            return explicit == "none" ? nil : explicit
        }
        guard NSClassFromString("XCTestCase") == nil else { return nil }
        let candidates = [
            "/tmp/fugue-\(getuid())/server.sock",
            NSHomeDirectory() + "/.local/state/fugue/server.sock",
        ]
        return candidates.first { FileManager.default.fileExists(atPath: $0) }
    }

    /// The registry's answer to `method`, or nil when no server runs here or it predates the
    /// registry (then callers use `remotes.json`). Errors the registry reports are thrown.
    static func call(_ method: String, _ params: [String: Any], environment: [String: String]) throws -> [String: Any]? {
        guard let path = socketPath(environment: environment),
              let connection = FramedSocket(path: path) else { return nil }
        defer { connection.close() }
        do {
            return try connection.rpc(method, params) as? [String: Any] ?? [:]
        } catch let failure as LocalControlFailure where failure.message.hasPrefix("method_not_found") {
            return nil
        } catch is FramedSocket.Unavailable {
            return nil
        }
    }

    static func host(from value: Any?) -> SavedHost? {
        guard let h = value as? [String: Any], let id = h["id"] as? String else { return nil }
        return SavedHost(
            id: id,
            cliName: h["cli_name"] as? String ?? "",
            name: h["name"] as? String ?? "",
            address: h["address"] as? String ?? "",
            kind: h["kind"] as? String ?? "",
            token: h["token"] as? String ?? "",
            hasToken: h["has_token"] as? Bool ?? false
        )
    }

    /// `--host NAME` in the server's list: `.some(host)`, `.some(nil)` when the server has no
    /// such host, nil when there is no registry to ask.
    public static func resolve(_ name: String, environment: [String: String]) throws -> SavedHost?? {
        do {
            guard let reply = try call("remote_hosts.resolve", ["name": name], environment: environment) else { return nil }
            return .some(host(from: reply["host"]))
        } catch let failure as LocalControlFailure where failure.message.hasPrefix("not_found") {
            return .some(nil)
        }
    }

    public static func list(environment: [String: String]) throws -> [SavedHost]? {
        guard let reply = try call("remote_hosts.list", [:], environment: environment) else { return nil }
        return (reply["hosts"] as? [Any] ?? []).compactMap { host(from: $0) }
    }

    /// Saves a host; nil when there is no registry.
    public static func add(name: String, address: String, token: String?, environment: [String: String]) throws -> SavedHost? {
        var params: [String: Any] = ["name": name, "address": address]
        if let token, !token.isEmpty { params["token"] = token }
        guard let reply = try call("remote_hosts.add", params, environment: environment) else { return nil }
        return host(from: reply["host"])
    }

    /// Forgets a host; nil when there is no registry.
    public static func remove(id: String, environment: [String: String]) throws -> Bool? {
        guard let reply = try call("remote_hosts.remove", ["id": id], environment: environment) else { return nil }
        return reply["removed"] as? Bool ?? false
    }
}

/// A blocking connection to a `fugue-server` socket (framed RPC: version 1, kind, 2 reserved,
/// stream id, little-endian length, payload).
final class FramedSocket {
    struct Unavailable: Error {}

    private let fd: Int32
    private var nextID = 0

    init?(path: String, timeoutSeconds: Int = 5) {
        guard UnixLineControlClient.owned(path, type: S_IFSOCK, privateMode: false),
              var addr = try? UnixLineControlClient.address(path) else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        UnixLineControlClient.configure(fd, timeoutSeconds: timeoutSeconds)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0, UnixLineControlClient.verifyPeerSameUser(fd) else {
            Darwin.close(fd)
            return nil
        }
        self.fd = fd
    }

    func close() {
        Darwin.close(fd)
    }

    private func readExactly(_ count: Int) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: min(max(count, 1), 65536))
        while data.count < count {
            let n = Darwin.read(fd, &buffer, min(buffer.count, count - data.count))
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw Unavailable() }
            data.append(buffer, count: n)
        }
        return data
    }

    /// Sends one request and returns its result; events in between are skipped.
    func rpc(_ method: String, _ params: [String: Any]) throws -> Any {
        nextID += 1
        let id = "cli\(nextID)"
        let body = try JSONSerialization.data(withJSONObject: ["id": id, "method": method, "params": params])
        do {
            try UnixLineControlClient.writeAll(RemoteControlClient.encodeFrame(kind: 0x01, payload: body), to: fd)
        } catch {
            throw Unavailable()
        }
        while true {
            let header = [UInt8](try readExactly(12))
            guard header[0] == 1 else { throw Unavailable() }
            let length = Int(header[8]) | Int(header[9]) << 8 | Int(header[10]) << 16 | Int(header[11]) << 24
            guard length <= 64 << 20 else { throw Unavailable() }
            let payload = try readExactly(length)
            guard header[1] == 0x81,
                  let reply = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
                  reply["id"] as? String == id else { continue }
            if reply["ok"] as? Bool == true { return reply["result"] ?? NSNull() }
            throw LocalControlFailure(reply["error"] as? String ?? "fugue-server refused the request")
        }
    }
}
