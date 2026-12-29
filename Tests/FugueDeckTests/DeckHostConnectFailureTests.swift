import Darwin
import FugueServerSettingsKit
import XCTest
@testable import FugueDeck

/// Why a remote host cannot be reached: Fugue Agents said "连接已断开" of every http host, whatever
/// went wrong. The Terminal's client has the same checks in `HostConnectFailureTests`.
final class DeckHostConnectFailureTests: XCTestCase {
    private var before = ServerSettingsLocalization.language

    override func setUp() {
        super.setUp()
        before = ServerSettingsLocalization.language
        ServerSettingsLocalization.language = .simplifiedChinese
    }

    override func tearDown() {
        ServerSettingsLocalization.language = before
        super.tearDown()
    }

    private func said(of port: UInt16) async -> String? {
        let client = DeckServerClient(host: DeckHostConfig(id: "far", name: "far", isLocal: false, url: "http://127.0.0.1:\(port)", token: "secret"))
        do {
            try await client.connect()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func testEachFailureHasItsOwnWords() async throws {
        let refused = await said(of: try AnsweringPort.closed())
        XCTAssertEqual(refused, "连接被拒绝")
        for (reply, words) in [
            ("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", "令牌缺失或不正确"),
            ("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", "转发服务器连不到这台主机"),
            ("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", "这个地址上没有 Fugue Server"),
        ] {
            let host = try AnsweringPort(reply)
            let answer = await said(of: host.port)
            host.stop()
            XCTAssertEqual(answer, words)
        }
    }

    /// Eight seconds, as the Terminal and the server wait.
    func testASilentHostTimesOut() async throws {
        let silent = try AnsweringPort(nil)
        let answer = await said(of: silent.port)
        silent.stop()
        XCTAssertEqual(answer, "连接超时")
    }
}

/// A port on this Mac that answers every connection with `reply` (nil: takes it and says nothing).
private final class AnsweringPort {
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
