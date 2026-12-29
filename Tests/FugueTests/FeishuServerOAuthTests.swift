import Foundation
import FugueConfigurationValue
import FugueControlProtocol
import XCTest
@testable import Fugue
import FugueTestDefaults

/// The Feishu user OAuth hosted by fugue-server (`feishu_oauth.v1`): the app hands its token
/// vault over once, then Settings and `fugue feishu auth` read the server's tokens. Runs a scratch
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

    func testTheAppsVaultIsHandedOverOnceAndSettingsShowTheServersAccount() throws {
        let client = try startServer()
        defer { client.disconnect() }
        XCTAssertTrue(client.supportsFeishuOAuth)
        // The server's bridge settings: off, so it contacts no Feishu.
        _ = try client.callRaw(method: "feishu.set_config", params: [
            "enabled": false, "app_id": appID, "app_secret": "sec_oauth", "owner_open_id": owner,
            "receive_id": owner, "receive_id_type": "open_id",
        ])

        // The app's vault with one token.
        let vaultURL = vaultDir.appendingPathComponent("feishu-user-oauth.json")
        let store = FeishuUserOAuthStore(vaultURL: vaultURL)
        let now = Date()
        let record = FeishuUserOAuthRecord(
            appID: appID, domain: .feishu, openID: owner, userName: "Dana",
            accessToken: "u-secret-access", refreshToken: "ur-secret-refresh", tokenType: "Bearer",
            expiresAt: now.addingTimeInterval(7200), refreshExpiresAt: now.addingTimeInterval(7 * 86400),
            grantedScopes: ["offline_access", "docx:document"], updatedAt: now
        )
        XCTAssertEqual(store.saveRecord(record, expectedEpoch: 0), .saved(record))

        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: MockFeishuMessaging(), userOAuthStore: store)
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: false, appID: appID, appSecret: "sec_oauth", targetID: owner, receiveIDType: .openID, ownerOpenID: owner
        ))
        FugueServerRuntime.shared = client
        coordinator.attachServerOAuthIfNeeded(revision: 1)
        XCTAssertTrue(runLoop(until: 5) { self.defaults.bool(forKey: FeishuBridgeCoordinator.userOAuthHandedToServerDefaultsKey) })
        XCTAssertTrue(runLoop(until: 5) { coordinator.serverUserOAuthStatus != nil })
        XCTAssertEqual(coordinator.currentUserOAuthRecord?.userName, "Dana", "Settings shows the server's account")

        let status = try XCTUnwrap(coordinator.serverUserOAuthStatus)
        XCTAssertEqual(status["authorized"] as? Bool, true)
        let text = String(decoding: try JSONSerialization.data(withJSONObject: status), as: UTF8.self)
        XCTAssertFalse(text.contains("u-secret-access") || text.contains("ur-secret-refresh"), "no token reaches the app")
        let shown = try XCTUnwrap(FeishuBridgeCoordinator.serverUserOAuthRecord(fromStatus: status))
        XCTAssertEqual(shown.userName, "Dana")
        XCTAssertEqual(shown.grantedScopes.sorted(), ["docx:document", "offline_access"])
        XCTAssertTrue(shown.isAccessTokenValid())
        XCTAssertTrue(shown.isRefreshable())

        // `fugue feishu auth token` is the server's now; a second hand-over is refused.
        let token = try client.feishuCLI(subcommand: "auth", args: ["auth_action": .string("token")], blockID: nil)
        XCTAssertEqual(token["access_token"] as? String, "u-secret-access")
        let again = try client.feishuOAuthImport(vault: FeishuBridgeCoordinator.userOAuthVaultJSON(url: vaultURL))
        XCTAssertEqual(again["imported"] as? Bool, false)

        // Revoke from Settings reaches the server.
        coordinator.revokeUserOAuthFromSettings()
        XCTAssertTrue(runLoop(until: 5) { (coordinator.serverUserOAuthStatus?["authorized"] as? Bool) == false })
        XCTAssertNil(coordinator.currentUserOAuthRecord)
    }
}
