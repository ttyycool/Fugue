import Foundation
import XCTest
@testable import FugueControlProtocol

/// `fugue browser`: CLI subcommand parsing, `FUGUE_PANE` normalization, SessionStart hook
/// discovery text, and Unix socket round-trip with Fugue Agents.
final class BrowserCommandTests: XCTestCase {
    private var socketPath = ""

    override func setUp() {
        super.setUp()
        socketPath = "/tmp/fugue-browser-test-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
    }

    override func tearDown() {
        unlink(socketPath)
        super.tearDown()
    }

    func testParsesAllBrowserSubcommandsAndFlags() throws {
        let nav = try BrowserCommand.parse(["open", "http://127.0.0.1:3000/app", "--id", "preview", "--wait-ms", "5000", "--ephemeral", "--json"])
        XCTAssertEqual(nav.action, "navigate")
        XCTAssertEqual(nav.id, "preview")
        XCTAssertTrue(nav.json)
        XCTAssertEqual(nav.params["url"], "http://127.0.0.1:3000/app")
        XCTAssertEqual(nav.params["wait_ms"], "5000")
        XCTAssertEqual(nav.params["ephemeral"], "true")

        let snap = try BrowserCommand.parse(["snapshot", "--interactive-only", "--max-elements", "50", "--id", "p1"])
        XCTAssertEqual(snap.action, "snapshot")
        XCTAssertEqual(snap.id, "p1")
        XCTAssertEqual(snap.params["interactive_only"], "true")
        XCTAssertEqual(snap.params["max_elements"], "50")

        let click = try BrowserCommand.parse(["click", "e3", "--js"])
        XCTAssertEqual(click.action, "click")
        XCTAssertEqual(click.params["target"], "e3")
        XCTAssertEqual(click.params["force_js"], "true")

        let hover = try BrowserCommand.parse(["hover", "e4"])
        XCTAssertEqual(hover.action, "hover")
        XCTAssertEqual(hover.params["target"], "e4")

        let fill = try BrowserCommand.parse(["fill", "e2", "hello world"])
        XCTAssertEqual(fill.action, "fill")
        XCTAssertEqual(fill.params["target"], "e2")
        XCTAssertEqual(fill.params["value"], "hello world")

        let select = try BrowserCommand.parse(["select", "e5", "pro"])
        XCTAssertEqual(select.action, "select")
        XCTAssertEqual(select.params["target"], "e5")
        XCTAssertEqual(select.params["value"], "pro")

        let press = try BrowserCommand.parse(["press", "Cmd+A", "--ref", "e2"])
        XCTAssertEqual(press.action, "press")
        XCTAssertEqual(press.params["key"], "Cmd+A")
        XCTAssertEqual(press.params["ref"], "e2")

        let scroll = try BrowserCommand.parse(["scroll", "bottom", "--px", "300", "--ref", "#list"])
        XCTAssertEqual(scroll.action, "scroll")
        XCTAssertEqual(scroll.params["direction"], "bottom")
        XCTAssertEqual(scroll.params["px"], "300")
        XCTAssertEqual(scroll.params["ref"], "#list")

        XCTAssertEqual(try BrowserCommand.parse(["back"]).action, "back")
        XCTAssertEqual(try BrowserCommand.parse(["forward"]).action, "forward")
        XCTAssertEqual(try BrowserCommand.parse(["reload"]).action, "reload")

        let wait = try BrowserCommand.parse(["wait", "--text", "Ready", "--network-idle", "--timeout-ms", "3000"])
        XCTAssertEqual(wait.action, "wait")
        XCTAssertEqual(wait.params["text"], "Ready")
        XCTAssertEqual(wait.params["network_idle"], "true")
        XCTAssertEqual(wait.params["timeout_ms"], "3000")

        let shot = try BrowserCommand.parse(["screenshot", "--out", "/tmp/a.png", "--full-page"])
        XCTAssertEqual(shot.action, "screenshot")
        XCTAssertEqual(shot.params["out"], "/tmp/a.png")
        XCTAssertEqual(shot.params["full_page"], "true")

        let eval = try BrowserCommand.parse(["eval", "document.title"])
        XCTAssertEqual(eval.action, "eval")
        XCTAssertEqual(eval.params["script"], "document.title")

        let console = try BrowserCommand.parse(["console", "--clear"])
        XCTAssertEqual(console.action, "console")
        XCTAssertEqual(console.params["clear"], "true")

        let net = try BrowserCommand.parse(["network", "--errors-only", "--clear"])
        XCTAssertEqual(net.action, "network")
        XCTAssertEqual(net.params["errors_only"], "true")
        XCTAssertEqual(net.params["clear"], "true")

        XCTAssertEqual(try BrowserCommand.parse(["ls"]).action, "ls")
        XCTAssertEqual(try BrowserCommand.parse(["close", "--id", "preview"]).id, "preview")
    }

    func testNormalizesBareFuguePaneUUIDAndSessionStartAdvertisesBrowser() throws {
        let parsed = try BrowserCommand.parse(["snapshot", "--id", "p1"])
        let payloadBare = BrowserCommand.requestPayload(
            parsed,
            environment: ["FUGUE_PANE": "1111-2222", "FUGUE_SESSION": "session:S"]
        )
        XCTAssertEqual(payloadBare["block_id"] as? String, "block:1111-2222")
        XCTAssertEqual(payloadBare["session_id"] as? String, "session:S")

        let payloadPrefixed = BrowserCommand.requestPayload(
            parsed,
            environment: ["FUGUE_PANE": "block:1111-2222"]
        )
        XCTAssertEqual(payloadPrefixed["block_id"] as? String, "block:1111-2222")

        let hook = try XCTUnwrap(ControlCLIParser.sessionStartOutput(
            whoami: ["session_id": "session:S", "window_id": "window:W", "block_id": "block:B"],
            agent: "claude",
            naming: false
        ))
        XCTAssertTrue(hook.contains("fugue open URL"))
        XCTAssertTrue(hook.contains("fugue browser"))
    }

    func testRejectsInvalidArguments() {
        XCTAssertThrowsError(try BrowserCommand.parse([]))
        XCTAssertThrowsError(try BrowserCommand.parse(["unknown"]))
        XCTAssertThrowsError(try BrowserCommand.parse(["navigate", "mailto:a@b.c"]))
        XCTAssertThrowsError(try BrowserCommand.parse(["fill", "e1"]))
        XCTAssertThrowsError(try BrowserCommand.parse(["select", "e1"]))
        XCTAssertThrowsError(try BrowserCommand.parse(["click"]))
        XCTAssertThrowsError(try BrowserCommand.parse(["hover"]))
        XCTAssertThrowsError(try BrowserCommand.parse(["scroll", "diagonal"]))
        XCTAssertThrowsError(try BrowserCommand.parse(["snapshot", "--bogus"]))
    }

    func testSendRequestRoundTripsOverUnixSocket() throws {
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
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(listen(fd, 1), 0)

        var received: [String: Any]?
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer { close(fd); done.signal() }
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            defer { close(client) }
            var data = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            while !data.contains(0x0A) {
                let n = read(client, &buf, buf.count)
                guard n > 0 else { break }
                data.append(contentsOf: buf[0..<n])
            }
            received = try? JSONSerialization.jsonObject(with: data.prefix { $0 != 0x0A }) as? [String: Any]
            let reply = Array("{\"ok\":true,\"value\":\"Fugue Test\"}\n".utf8)
            _ = write(client, reply, reply.count)
        }

        let res = BrowserCommand.sendRequest(
            ["op": "browser", "action": "eval", "script": "document.title", "id": "tab-1"],
            socketPath: socketPath,
            timeoutSec: 5
        )
        _ = done.wait(timeout: .now() + 5)

        switch res {
        case .failure(let err):
            XCTFail("unexpected failure: \(err.localizedDescription)")
        case .success(let obj):
            XCTAssertEqual(obj["ok"] as? Bool, true)
            XCTAssertEqual(obj["value"] as? String, "Fugue Test")
        }
        XCTAssertEqual(received?["op"] as? String, "browser")
        XCTAssertEqual(received?["action"] as? String, "eval")
        XCTAssertEqual(received?["id"] as? String, "tab-1")
    }
}
