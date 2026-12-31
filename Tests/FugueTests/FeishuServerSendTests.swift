import Foundation
import FugueConfigurationValue
import FugueControlProtocol
import XCTest
@testable import Fugue
import FugueTestDefaults

/// `fugue feishu send|chats|status` answered by fugue-server (`feishu_send.v1`): the app's control
/// socket forwards them through `feishu.cli` and shows the server's reply or refusal as its own.
/// Runs a scratch `fugue-server` (`server/target/debug`) without Feishu credentials, so nothing
/// reaches Feishu.
@MainActor
final class FeishuServerSendTests: XCTestCase {
    private var proc: Process?
    private var stateDir: URL!
    private var previousRuntime: FugueServerClient?

    override func setUp() async throws {
        try await super.setUp()
        previousRuntime = FugueServerRuntime.shared
    }

    override func tearDown() async throws {
        FugueServerRuntime.shared = previousRuntime
        if let proc, proc.isRunning {
            proc.terminate()
            proc.waitUntilExit()
        }
        if let stateDir { try? FileManager.default.removeItem(at: stateDir) }
        try await super.tearDown()
    }

    private func serverBinary() -> URL? {
        let debug = TestServerBinary.url(.debug)
        return FileManager.default.isExecutableFile(atPath: debug.path) ? debug : nil
    }

    private func runLoop(until timeout: TimeInterval, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    private func startServer() throws -> FugueServerClient {
        guard let bin = serverBinary() else {
            throw XCTSkip("fugue-server is not built (cargo build -p fugue-server)")
        }
        stateDir = URL(fileURLWithPath: "/tmp/fg-fsnd-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = bin
        p.arguments = ["--state-dir", stateDir.path, "--http-bind", "none"]
        var env = ProcessInfo.processInfo.environment
        env["FUGUE_REMOTES_FILE"] = stateDir.appendingPathComponent("remotes.json").path
        p.environment = env
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        proc = p
        let sock = stateDir.appendingPathComponent("server.sock").path
        XCTAssertTrue(runLoop(until: 8) { FileManager.default.fileExists(atPath: sock) }, "fugue-server did not start")
        let client = FugueServerClient(stateDirectory: stateDir)
        XCTAssertTrue(runLoop(until: 4) { client.tryConnect() })
        XCTAssertTrue(runLoop(until: 4) { client.features != nil }, "the server did not say what it supports")
        return client
    }

    func testTheServerAnswersSendAndStatusAndItsRefusalsKeepTheirCodes() async throws {
        let client = try startServer()
        defer { client.disconnect() }
        XCTAssertTrue(client.supportsFeishuSend)
        XCTAssertTrue(FeishuBridgeCoordinator.serverAnswersFeishuCLI("send"))
        XCTAssertTrue(FeishuBridgeCoordinator.serverAnswersFeishuCLI("user_send"))
        XCTAssertTrue(FeishuBridgeCoordinator.serverAnswersFeishuCLI("trigger_reply"))
        XCTAssertTrue(client.features?.contains("feishu_personal_trigger.v1") == true)
        do {
            _ = try await FeishuBridgeCoordinator.forwardFeishuCLI(
                subcommand: "trigger_reply", args: ["text": .string("Example")], blockID: nil, client: client)
            XCTFail("An unrelated terminal cannot reply to a trigger")
        } catch let failure as LocalControlFailure {
            XCTAssertEqual(failure.code, .permissionDenied)
        }
        XCTAssertTrue(client.features?.contains("feishu_send_as_user.v1") == true)
        let personal = try await FeishuBridgeCoordinator.forwardFeishuCLI(
            subcommand: "user_send", args: ["action": .string("auth_status")], blockID: nil, client: client)
        XCTAssertEqual(personal["enabled"] as? Bool, false)
        XCTAssertNil(personal["access_token"])
        do {
            _ = try await FeishuBridgeCoordinator.forwardFeishuCLI(
                subcommand: "send", args: ["as_user": .bool(true), "chat_id": .string("oc_group"), "text": .string("Draft")],
                blockID: nil, client: client)
            XCTFail("Personal sending must start disabled")
        } catch let failure as LocalControlFailure {
            XCTAssertEqual(failure.code, .permissionDenied)
            XCTAssertEqual(failure.details?["reason"], .string("feature_disabled"))
        }
        XCTAssertTrue(FeishuBridgeCoordinator.serverAnswersFeishuCLI("STATUS"))
        XCTAssertFalse(FeishuBridgeCoordinator.serverAnswersFeishuCLI("title"), "the topic title stays the app's")

        let status = try await FeishuBridgeCoordinator.forwardFeishuCLI(subcommand: "status", args: [:], blockID: nil, client: client)
        XCTAssertEqual(status["enabled"] as? Bool, false)
        XCTAssertEqual(status["has_credentials"] as? Bool, false)
        XCTAssertNotNil(status["bound_topics_count"])

        do {
            _ = try await FeishuBridgeCoordinator.forwardFeishuCLI(
                subcommand: "send", args: ["text": .string("hi")], blockID: "block:NOPE", client: client
            )
            XCTFail("a send without credentials is refused")
        } catch let failure as LocalControlFailure {
            XCTAssertEqual(failure.message, "Feishu bot credentials are not configured")
            XCTAssertEqual(failure.code, .permissionDenied)
        }
    }

    func testAPartialSendFailureKeepsItsDetails() {
        let failure = FugueServerClient.localControlFailure(fromServerFailure: [
            "message": "Failed on chunk 3/4 (already sent 2/4 chunks; sent message_ids: [om_1, om_2]).",
            "code": "internal_error",
            "details": ["partial_send": true, "sent_chunks": 2.0, "sent_message_ids": ["om_1", "om_2"]],
        ])
        XCTAssertEqual(failure.code, .internalError)
        XCTAssertEqual(failure.details?["partial_send"], .bool(true))
        XCTAssertEqual(failure.details?["sent_chunks"], .number(2))
        XCTAssertEqual(failure.details?["sent_message_ids"], .array([.string("om_1"), .string("om_2")]))
        let payload = LocalControlServer.errorReplyPayload(for: failure)
        XCTAssertEqual(payload["partial_send"] as? Bool, true, "the CLI's --json sees the details")
        XCTAssertEqual(FugueServerClient.localControlFailure(fromServerFailure: ["message": "x", "code": "bogus"]).code, .internalError)
    }

    func testAControlBlockNamesTheServersBlock() {
        let coordinator = FeishuBridgeCoordinator(defaults: TestDefaults.suite("fugue-send-\(UUID().uuidString)")!, messaging: MockFeishuMessaging())
        XCTAssertNil(coordinator.serverBlockID(forControlBlock: nil))
        XCTAssertEqual(coordinator.serverBlockID(forControlBlock: "block:ABC-123"), "block:ABC-123", "a server terminal names its own block")
        let unknownPane = UUID().uuidString
        XCTAssertEqual(coordinator.serverBlockID(forControlBlock: unknownPane), unknownPane)
    }

    /// The exit cache (`feishu_exit_cache.v1`): handed over once, the server keeps the texts.
    func testTheExitCacheIsHandedOverOnce() throws {
        let client = try startServer()
        defer { client.disconnect() }
        let suite = TestDefaults.name("fugue-exit-cache-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: MockFeishuMessaging())
        FugueServerRuntime.shared = client
        coordinator.attachServerExitCacheIfNeeded()
        XCTAssertTrue(defaults.bool(forKey: FeishuBridgeCoordinator.exitCacheHandedToServerDefaultsKey))
        let raw = try client.callRaw(method: "feishu.exit_cache.import", params: ["entries": ["block:X": "last words"]])
        let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
        XCTAssertEqual(reply["imported"] as? Int, 1)
        let file = stateDir.appendingPathComponent("feishu-exit-cache/block_X.txt")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "last words")
    }

    private struct RecordingRegistrationClient: FeishuRegistrationHTTPClient {
        let calls: NSMutableArray
        func postForm(url: URL, parameters: [(String, String)]) async throws -> (statusCode: Int, data: Data) {
            calls.add(url.absoluteString)
            return (200, Data("{}".utf8))
        }
    }

    /// The Settings registration goes through a server that runs it (`feishu_registration.v1`),
    /// straight to Feishu without one. Nothing here reaches Feishu: the server refuses a URL that
    /// is not a registration endpoint, and the fallback is a recorder.
    func testTheSettingsRegistrationGoesThroughTheServer() async throws {
        let calls = NSMutableArray()
        let http = ServerAwareRegistrationHTTPClient(fallback: RecordingRegistrationClient(calls: calls))
        FugueServerRuntime.shared = nil
        let url = try XCTUnwrap(URL(string: "https://example.invalid/oauth/v1/app/registration"))
        _ = try await http.postForm(url: url, parameters: [("action", "init")])
        XCTAssertEqual(calls.count, 1, "no server: the app's own client")

        let client = try startServer()
        defer { client.disconnect() }
        XCTAssertTrue(client.supportsFeishuRegistration)
        FugueServerRuntime.shared = client
        do {
            _ = try await http.postForm(url: url, parameters: [("action", "init")])
            XCTFail("the server only posts to Feishu's registration endpoints")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("not a Feishu registration endpoint"), error.localizedDescription)
        }
        XCTAssertEqual(calls.count, 1, "the request went to the server, not the fallback")
    }
}
