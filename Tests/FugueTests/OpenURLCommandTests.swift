import Foundation
import XCTest
@testable import FugueControlProtocol

/// `fugue open`: Deck shows the page when it answers yes; otherwise the browser, unless
/// --no-fallback.
final class OpenURLCommandTests: XCTestCase {
    private var socketPath = ""

    override func setUp() {
        super.setUp()
        // Short: a Unix socket path is limited to 104 bytes.
        socketPath = "/tmp/fugue-open-test-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
    }

    override func tearDown() {
        unlink(socketPath)
        super.tearDown()
    }

    /// Answers one connection with `reply` and hands back the request line it read.
    private func serveOnce(reply: String) throws -> () -> [String: Any]? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(listen(fd, 1), 0)
        var request: [String: Any]?
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer { close(fd); done.signal() }
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            defer { close(client) }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while !data.contains(0x0A) {
                let n = read(client, &buffer, buffer.count)
                guard n > 0 else { break }
                data.append(contentsOf: buffer[0..<n])
            }
            request = try? JSONSerialization.jsonObject(with: data.prefix { $0 != 0x0A }) as? [String: Any]
            let out = Array((reply + "\n").utf8)
            _ = write(client, out, out.count)
        }
        return {
            _ = done.wait(timeout: .now() + 5)
            return request
        }
    }

    func testDeckShowsThePageWhenItSaysYes() throws {
        let received = try serveOnce(reply: #"{"ok":true,"shown":false}"#)
        var browserOpened = false
        let options = try OpenURLCommand.parse(["http://127.0.0.1:8080/preview?x=1", "--id", "studio-1"])
        let outcome = OpenURLCommand.open(
            options,
            environment: ["FUGUE_PANE": "ABC", "FUGUE_SESSION": "session:S"],
            socketPath: socketPath
        ) { _ in browserOpened = true; return true }
        XCTAssertEqual(outcome, .deck(shown: false), "it waits in a conversation not on screen")
        XCTAssertFalse(browserOpened)
        let request = try XCTUnwrap(received())
        XCTAssertEqual(request["op"] as? String, "open_url")
        XCTAssertEqual(request["url"] as? String, "http://127.0.0.1:8080/preview?x=1")
        XCTAssertEqual(request["id"] as? String, "studio-1")
        XCTAssertEqual(request["block_id"] as? String, "block:ABC")
        XCTAssertEqual(request["session_id"] as? String, "session:S")
    }

    func testWithoutDeckThePageGoesToTheBrowser() throws {
        var opened: URL?
        let options = try OpenURLCommand.parse(["https://example.com/a"])
        let outcome = OpenURLCommand.open(options, environment: [:], socketPath: socketPath) { opened = $0; return true }
        XCTAssertEqual(outcome, .browser(reason: "Fugue Agents is not open"))
        XCTAssertEqual(opened?.absoluteString, "https://example.com/a")
    }

    func testDeckSayingNoAlsoFallsBack() throws {
        _ = try serveOnce(reply: #"{"ok":false,"error":"no window"}"#)
        var opened = false
        let options = try OpenURLCommand.parse(["https://example.com/a"])
        let outcome = OpenURLCommand.open(options, environment: [:], socketPath: socketPath) { _ in opened = true; return true }
        XCTAssertEqual(outcome, .browser(reason: "Fugue Agents: no window"))
        XCTAssertTrue(opened)
    }

    func testNoFallbackFailsInsteadOfOpeningTheBrowser() throws {
        var opened = false
        let options = try OpenURLCommand.parse(["https://example.com/a", "--no-fallback"])
        let outcome = OpenURLCommand.open(options, environment: [:], socketPath: socketPath) { _ in opened = true; return true }
        XCTAssertEqual(outcome, .failed(reason: "Fugue Agents is not open"))
        XCTAssertFalse(opened)
    }

    func testOnlyWebAndFileURLsAreAccepted() throws {
        XCTAssertEqual(try OpenURLCommand.parse(["/tmp/x.html"]).url, URL(fileURLWithPath: "/tmp/x.html"))
        XCTAssertThrowsError(try OpenURLCommand.parse(["mailto:a@b.c"]))
        XCTAssertThrowsError(try OpenURLCommand.parse([]))
        XCTAssertThrowsError(try OpenURLCommand.parse(["https://a", "https://b"]))
    }
}
