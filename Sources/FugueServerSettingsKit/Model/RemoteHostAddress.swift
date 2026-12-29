import Foundation

/// An address typed into Add Remote Host, read as the Terminal's dialog reads it
/// (`ParsedRemoteHostAddress.parse`, which fugue-server's `remote_hosts.add` follows too):
/// `http(s)://host[:port]` (`ws(s)://` reads as `http(s)://`; a relay's `/t/<tunnel>` path is
/// kept, `/mobile?token=…` is not), `ssh://user@host[:port]` or `user@host`, a bare `host:port`,
/// or an absolute socket path. `ServerSettingsDriftTests` (FugueTests) compares it with the
/// Terminal's parser.
public struct RemoteHostAddress: Equatable, Sendable {
    /// `http`, `https`, `ssh` or `unixSocket`.
    public let kind: String
    /// The address as it is saved: without the pairing link's page and token.
    public let normalized: String
    /// What names the host when it is given no name.
    public let displayHost: String
    /// The `token` of a pasted pairing link.
    public let token: String?
    /// The relay tunnel an address goes through (`/t/<tunnel>`).
    public let relayTunnelID: String?

    public var isRelayed: Bool { relayTunnelID != nil }
    public var isWeb: Bool { kind == "http" || kind == "https" }

    /// Why an address is refused, in the Terminal's words.
    public enum ParseError: LocalizedError, Equatable {
        case empty
        case containsWhitespace
        case invalidURL
        case invalidSSH
        case invalidSocket
        case invalidAddress(String)

        public var errorDescription: String? {
            switch self {
            case .empty: return SL("Enter a server’s address, an ssh:// login, or a socket path.")
            case .containsWhitespace: return SL("Host address cannot contain spaces.")
            case .invalidURL:
                return SL("Enter an HTTP or HTTPS URL, an ssh:// address, a bare hostname and port, or an absolute socket path.")
            case .invalidSSH: return SL("Enter a valid SSH address, such as ssh://user@host.")
            case .invalidSocket: return SL("Enter an absolute Unix socket path, such as /tmp/fugue/server.sock.")
            case .invalidAddress(let raw):
                return SL(format: "“%@” is not an HTTP, HTTPS, or ssh:// address or an absolute socket path", raw)
            }
        }
    }

    /// `/t/<tunnel>` (or `/prefix/t/<tunnel>`) in a relay link's path, whatever follows it.
    static func relayPathPrefix(in path: String) -> (prefix: String, tunnelID: String)? {
        let segments = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let index = segments.firstIndex(of: "t"), index + 1 < segments.count else { return nil }
        let tunnel = segments[index + 1]
        guard tunnel.count >= 8, tunnel.count <= 64,
              tunnel.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else { return nil }
        return ("/" + segments[0...(index + 1)].joined(separator: "/"), tunnel)
    }

    public static func parse(_ raw: String) -> Result<RemoteHostAddress, ParseError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.empty) }
        guard !trimmed.contains(where: { $0.isWhitespace }) else { return .failure(.containsWhitespace) }

        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~/") {
            let expanded = (trimmed as NSString).expandingTildeInPath
            guard expanded.count > 1 else { return .failure(.invalidSocket) }
            let url = URL(fileURLWithPath: expanded)
            let last = url.lastPathComponent
            let parent = url.deletingLastPathComponent().lastPathComponent
            let label = (last == "server.sock" && !parent.isEmpty && parent != "/") ? parent : last
            return .success(.init(kind: "unixSocket", normalized: expanded, displayHost: label, token: nil, relayTunnelID: nil))
        }

        let lower = trimmed.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("ws://") || lower.hasPrefix("wss://") {
            guard let components = URLComponents(string: trimmed), let host = components.host, !host.isEmpty else {
                return .failure(.invalidURL)
            }
            let secure = lower.hasPrefix("https://") || lower.hasPrefix("wss://")
            let port = components.port.map { ":\($0)" } ?? ""
            let relay = relayPathPrefix(in: components.path)
            return .success(.init(kind: secure ? "https" : "http",
                                  normalized: "\(secure ? "https" : "http")://\(host)\(port)\(relay?.prefix ?? "")",
                                  displayHost: relay?.tunnelID ?? (host + port),
                                  token: components.queryItems?.first(where: { $0.name == "token" })?.value,
                                  relayTunnelID: relay?.tunnelID))
        }

        if lower.hasPrefix("ssh://") || trimmed.contains("@") {
            guard let components = URLComponents(string: lower.hasPrefix("ssh://") ? trimmed : "ssh://\(trimmed)"),
                  let host = components.host, !host.isEmpty else { return .failure(.invalidSSH) }
            let target = components.user.flatMap { $0.isEmpty ? nil : "\($0)@\(host)" } ?? host
            return .success(.init(kind: "ssh", normalized: "ssh://\(target)" + (components.port.map { ":\($0)" } ?? ""),
                                  displayHost: host, token: nil, relayTunnelID: nil))
        }

        // A bare `hostname:port`.
        if let colon = trimmed.lastIndex(of: ":"), !trimmed.contains("://"),
           let port = Int(trimmed[trimmed.index(after: colon)...]), port > 0, port <= 65535,
           colon > trimmed.startIndex,
           let host = URLComponents(string: "http://\(trimmed)")?.host, !host.isEmpty {
            return .success(.init(kind: "http", normalized: "http://\(host):\(port)", displayHost: "\(host):\(port)",
                                  token: nil, relayTunnelID: nil))
        }

        return .failure(.invalidAddress(trimmed))
    }
}
