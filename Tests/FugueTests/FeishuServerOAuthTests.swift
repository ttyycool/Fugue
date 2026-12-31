import Foundation
import FugueConfigurationValue
import FugueControlProtocol
import XCTest
@testable import Fugue
import FugueTestDefaults

/// The Feishu user OAuth hosted by fugue-server (`feishu_oauth.v1`): the app hands the token vault
/// of its earlier versions over once, then `fugue feishu auth` reads the server's tokens. Runs a scratch
/// `fugue-server` (`server/target/debug`) with the bridge off, so nothing reaches Feishu.
@MainActor
final class FeishuServerOAuthTests: XCTestCase {
    private var proc: Process?
    private var stateDir: URL!
    private var previousRuntime: FugueServerClient?
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var vaultDir: URL!

    override func setUp() async throws {
        try await super.setUp()
        previousRuntime = FugueServerRuntime.shared
        suiteName = TestDefaults.name("fugue-feishu-server-oauth-" + UUID().uuidString)
        defaults = TestDefaults.suite(suiteName)
        vaultDir = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-oauth-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws {
        FugueServerRuntime.shared = previousRuntime
        if let proc, proc.isRunning {
            proc.terminate()
            proc.waitUntilExit()
        }
        if let stateDir { try? FileManager.default.removeItem(at: stateDir) }
        if let vaultDir { try? FileManager.default.removeItem(at: vaultDir) }
        if let suiteName { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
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
        stateDir = URL(fileURLWithPath: "/tmp/fg-foau-\(UUID().uuidString.prefix(8))", isDirectory: true)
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

    private let owner = "ou_7d8a6e6df7621556ce0d21922b676706"
    private let appID = "cli_test_app"

    /// The vault file as the app's own OAuth wrote it before the server kept the tokens.
    private func writeVault(_ url: URL, now: Date = Date()) throws {
        let iso = ISO8601DateFormatter()
        let record: [String: Any] = [
            "appID": appID, "domain": FeishuBridgeDomain.feishu.rawValue, "openID": owner, "userName": "Dana",
            "accessToken": "u-secret-access", "refreshToken": "ur-refresh", "tokenType": "Bearer",
            "expiresAt": iso.string(from: now.addingTimeInterval(7200)),
            "refreshExpiresAt": iso.string(from: now.addingTimeInterval(7 * 86400)),
            "grantedScopes": ["offline_access", "docx:document"], "updatedAt": iso.string(from: now),
        ]
        let vault: [String: Any] = ["format": 1, "records": ["\(appID):\(owner)": record], "epochs": [String: Any]()]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: vault).write(to: url)
    }

    func testTheAppsVaultIsHandedOverOnce() throws {
        let client = try startServer()
        defer { client.disconnect() }
        XCTAssertTrue(client.supportsFeishuOAuth)
        // The server's bridge settings: off, so it contacts no Feishu.
        _ = try client.callRaw(method: "feishu.set_config", params: [
            "enabled": false, "app_id": appID, "app_secret": "sec_oauth", "owner_open_id": owner,
            "receive_id": owner, "receive_id_type": "open_id",
        ])

        let vaultURL = vaultDir.appendingPathComponent("feishu-user-oauth.json")
        try writeVault(vaultURL)
        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: MockFeishuMessaging(), userOAuthVaultURL: vaultURL)
        FugueServerRuntime.shared = client
        coordinator.attachServerOAuthIfNeeded()
        XCTAssertTrue(runLoop(until: 5) { self.defaults.bool(forKey: FeishuBridgeCoordinator.userOAuthHandedToServerDefaultsKey) })

        let status = try client.feishuCLI(subcommand: "auth", args: ["auth_action": .string("status")], blockID: nil)
        XCTAssertEqual(status["authorized"] as? Bool, true)
        let account = try XCTUnwrap(status["account"] as? [String: Any])
        XCTAssertEqual(account["user_name"] as? String, "Dana")
        XCTAssertEqual((account["granted_scopes"] as? [String])?.sorted(), ["docx:document", "offline_access"])
        XCTAssertEqual(account["access_valid"] as? Bool, true)
        XCTAssertEqual(account["refreshable"] as? Bool, true)
        let text = String(decoding: try JSONSerialization.data(withJSONObject: status), as: UTF8.self)
        XCTAssertFalse(text.contains("u-secret-access") || text.contains("ur-refresh"), "the status shows no token")

        // `fugue feishu auth token` is the server's now; a second hand-over is refused.
        let token = try client.feishuCLI(subcommand: "auth", args: ["auth_action": .string("token")], blockID: nil)
        XCTAssertEqual(token["access_token"] as? String, "u-secret-access")
        let again = try client.feishuOAuthImport(vault: FeishuBridgeCoordinator.userOAuthVaultJSON(url: vaultURL))
        XCTAssertEqual(again["imported"] as? Bool, false)
    }
}
