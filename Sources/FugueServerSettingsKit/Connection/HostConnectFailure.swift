import Foundation

/// Why a remote host's `fugue-server` could not be reached, in the words the Terminal, Fugue Agents
/// and the Web Shell page share. The server dials hosts for the page itself and says the same
/// (`HOST_*` in `server/crates/fugue-server/src/remote_web.rs`).
public enum HostConnectFailure: LocalizedError, Equatable, CaseIterable, Sendable {
    case refused, timedOut, hostNotFound, unreachable, tokenRejected, behindRelay, notFugueServer, insecure

    /// In English; the Terminal translates it with its own table, the others with `SL`.
    public var text: String {
        switch self {
        case .refused: return "Connection refused"
        case .timedOut: return "Connection timed out"
        case .hostNotFound: return "Host name not found"
        case .unreachable: return "The network cannot reach this host"
        case .tokenRejected: return "The token is missing or wrong"
        case .behindRelay: return "The relay cannot reach this host"
        case .notFugueServer: return "No Fugue Server at this address"
        case .insecure: return "Secure connection failed"
        }
    }

    public var errorDescription: String? { SL(text) }

    /// What `error` (a WebSocket's, with the HTTP answer its handshake got) says about the host; nil
    /// when it says nothing of use, such as a connection that was open and ended.
    public init?(_ error: any Error, response: URLResponse? = nil) {
        if let http = response as? HTTPURLResponse, http.statusCode != 101, let failure = Self(status: http.statusCode) {
            self = failure
            return
        }
        // URLSession says "could not connect" for a refused port and for a host out of reach alike;
        // the socket's own error, further in, tells them apart.
        var codes: [URLError.Code] = [], next: NSError? = error as NSError
        while let current = next {
            let posix = current.domain == NSPOSIXErrorDomain ? current.code
                : current.userInfo["_kCFStreamErrorDomainKey"] as? Int == 1 ? current.userInfo["_kCFStreamErrorCodeKey"] as? Int : nil
            if let posix, let failure = Self(posix: Int32(truncatingIfNeeded: posix)) {
                self = failure
                return
            }
            if current.domain == NSURLErrorDomain { codes.append(URLError.Code(rawValue: current.code)) }
            next = current.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        guard let failure = codes.lazy.compactMap(Self.init(code:)).first else { return nil }
        self = failure
    }

    /// An answer that was not the WebSocket's.
    init?(status: Int) {
        switch status {
        case 401, 403: self = .tokenRejected
        case 502, 503, 504: self = .behindRelay
        case 200...: self = .notFugueServer
        default: return nil
        }
    }

    init?(posix: Int32) {
        switch posix {
        case ECONNREFUSED: self = .refused
        case ETIMEDOUT: self = .timedOut
        case EHOSTUNREACH, EHOSTDOWN, ENETUNREACH, ENETDOWN: self = .unreachable
        default: return nil
        }
    }

    init?(code: URLError.Code) {
        switch code {
        case .timedOut: self = .timedOut
        case .cannotFindHost, .dnsLookupFailed: self = .hostNotFound
        case .cannotConnectToHost: self = .refused
        case .badServerResponse, .cannotParseResponse: self = .notFugueServer
        case .notConnectedToInternet, .internationalRoamingOff, .dataNotAllowed: self = .unreachable
        case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .clientCertificateRejected,
             .clientCertificateRequired: self = .insecure
        default: return nil
        }
    }
}
