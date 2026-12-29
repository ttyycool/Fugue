import Darwin
import FugueServerSettingsKit
import XCTest
@testable import Fugue

/// Why a remote host cannot be reached (`HostConnectFailure`): the Terminal said "Not connected to
/// fugue-server" whatever went wrong. Fugue Agents' client has the same checks in
/// `DeckHostConnectFailureTests`, the server's in `remote_web.rs`.
final class HostConnectFailureTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private var language = Localization.shared.language

    override func setUp() {
        super.setUp()
        language = Localization.shared.language
        Localization.shared.set(.english)
    }

    override func tearDown() {
        Localization.shared.set(language)
        super.tearDown()
    }

    /// What the client says of the host on `port`.
    private func said(of port: UInt16, timeout: TimeInterval = 8, scheme: String = "ws") -> String? {
        let client = FugueServerClient(remoteHostID: UUID(), remoteHostName: "far")
        defer { client.disconnect() }
        do {
            try client.connectWebSocket(wsURL: URL(string: "\(scheme)://127.0.0.1:\(port)/v1/ws")!, bearerToken: "secret", timeout: timeout)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func testEachFailureHasItsOwnWords() throws {
        XCTAssertEqual(said(of: try AnsweringPort.closed()), "Connection refused")
        for (reply, words) in [
            ("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", "The token is missing or wrong"),
            ("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", "The relay cannot reach this host"),
            ("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", "No Fugue Server at this address"),
        ] {
            let host = try AnsweringPort(reply)
            defer { host.stop() }
            XCTAssertEqual(said(of: host.port), words)
        }
        let silent = try AnsweringPort(nil)
        defer { silent.stop() }
        XCTAssertEqual(said(of: silent.port, timeout: 1), "Connection timed out")
    }

    func testTheWordsAreChineseOnAChineseInterface() throws {
        Localization.shared.set(.simplifiedChinese)
        XCTAssertEqual(said(of: try AnsweringPort.closed()), "连接被拒绝")
        let host = try AnsweringPort("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        defer { host.stop() }
        XCTAssertEqual(said(of: host.port), "令牌缺失或不正确")
    }

    func testTheSystemsErrorsAreTold() {
        func failure(_ code: URLError.Code, posix: Int32? = nil) -> HostConnectFailure? {
            let under = posix.map { NSError(domain: "kCFErrorDomainCFNetwork", code: -1004,
                                            userInfo: ["_kCFStreamErrorDomainKey": 1, "_kCFStreamErrorCodeKey": Int($0)]) }
            return HostConnectFailure(NSError(domain: NSURLErrorDomain, code: code.rawValue, userInfo: under.map { [NSUnderlyingErrorKey: $0] } ?? [:]),
                                      response: nil)
        }
        XCTAssertEqual(failure(.cannotFindHost), .hostNotFound)
        XCTAssertEqual(failure(.timedOut), .timedOut)
        XCTAssertEqual(failure(.cannotConnectToHost, posix: ECONNREFUSED), .refused)
        // "Could not connect" too, and nothing was refused.
        XCTAssertEqual(failure(.cannotConnectToHost, posix: EHOSTUNREACH), .unreachable)
        XCTAssertEqual(failure(.cannotConnectToHost, posix: ENETUNREACH), .unreachable)
        XCTAssertEqual(failure(.notConnectedToInternet), .unreachable)
        XCTAssertEqual(failure(.serverCertificateUntrusted), .insecure)
        XCTAssertNil(failure(.networkConnectionLost), "a connection that ended says nothing of why")
    }

    /// The server (for the web page) and the page say the same words, and both tables have Chinese.
    func testTheWordsAreTheSameEverywhere() throws {
        func text(_ path: String) throws -> String { try String(contentsOf: Self.root.appendingPathComponent(path), encoding: .utf8) }
        let server = try text("server/crates/fugue-server/src/remote_web.rs"), page = try text("clients/fugue-web/palette.js")
        let said = try XCTUnwrap(page.range(of: "var HOST_SAID=[").flatMap { start in
            page.range(of: "];", range: start.upperBound..<page.endIndex).map { page[start.upperBound..<$0.lowerBound] }
        })
        Localization.shared.set(.simplifiedChinese)
        let before = ServerSettingsLocalization.language
        ServerSettingsLocalization.language = .simplifiedChinese
        defer { ServerSettingsLocalization.language = before }
        for failure in HostConnectFailure.allCases {
            XCTAssertTrue(server.contains(": &str = \"\(failure.text)\";"), "remote_web.rs lacks “\(failure.text)”")
            XCTAssertTrue(said.contains("'\(failure.text)'"), "HOST_SAID lacks “\(failure.text)”")
            XCTAssertNotEqual(L(failure.text), failure.text)
            XCTAssertEqual(SL(failure.text), L(failure.text))
        }
    }
}

/// A port on this Mac that answers every connection with `reply` (nil: takes it and says nothing).
final class AnsweringPort {
    let port: UInt16
    private let listener: Int32
    private var taken: [Int32] = []
    private let lock = NSLock()

    init(_ reply: String?) throws {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        listener = socket
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { raw in
                Darwin.bind(socket, raw, length) == 0 && getsockname(socket, raw, &length) == 0
            }
        }
        guard bound, listen(socket, 8) == 0 else { throw POSIXError(.EADDRINUSE) }
        port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread { [weak self] in
            while true {
                let client = accept(socket, nil, nil)
                guard client >= 0 else { return }
                if let reply {
                    var buffer = [UInt8](repeating: 0, count: 4096)
                    _ = read(client, &buffer, buffer.count)
                    _ = reply.withCString { write(client, $0, strlen($0)) }
                    close(client)
                } else {
                    self?.lock.withLock { self?.taken.append(client) }
                }
            }
        }
    }

    /// A port nothing listens on.
    static func closed() throws -> UInt16 { try AnsweringPort(nil).stop() }

    @discardableResult func stop() -> UInt16 {
        shutdown(listener, SHUT_RDWR)
        close(listener)
        lock.withLock { taken.forEach { close($0) }; taken = [] }
        return port
    }
}
