import Foundation
import XCTest
@testable import Fugue
import FugueTestDefaults

/// Collaborator grants kept by fugue-server (`feishu_grants.v1`): the app hands its grants over
/// once and mirrors the server's list into its preferences. The settings page changes them on the
/// server.
/// Runs a scratch `fugue-server` (`server/target/debug`) with the bridge off, so nothing reaches
/// Feishu.
@MainActor
final class FeishuServerGrantsTests: XCTestCase {
    private var proc: Process?
    private var stateDir: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var previousRuntime: FugueServerClient?

    override func setUp() async throws {
        try await super.setUp()
        suiteName = TestDefaults.name("fugue-feishu-server-grants-" + UUID().uuidString)
        defaults = TestDefaults.suite(suiteName)
        previousRuntime = FugueServerRuntime.shared
    }

    override func tearDown() async throws {
        FugueServerRuntime.shared = previousRuntime
        if let proc, proc.isRunning {
            proc.terminate()
            proc.waitUntilExit()
        }
        if let stateDir { try? FileManager.default.removeItem(at: stateDir) }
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
        stateDir = URL(fileURLWithPath: "/tmp/fg-fgra-\(UUID().uuidString.prefix(8))", isDirectory: true)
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

    /// A coordinator with the bridge configured but off, so neither side contacts Feishu.
    private func makeCoordinator() -> FeishuBridgeCoordinator {
        let coordinator = FeishuBridgeCoordinator(defaults: defaults)
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: false,
            appID: "cli_test_app",
            appSecret: "sec_launcher",
            targetID: "ou_7d8a6e6df7621556ce0d21922b676706",
            receiveIDType: .openID,
            ownerOpenID: "ou_7d8a6e6df7621556ce0d21922b676706"
        ))
        return coordinator
    }

    private let alice = "ou_5c1d9e8f7a6b5c4d3e2f1a0b9c8d7e6f"

    private func serverGrants(_ client: FugueServerClient) -> [[String: Any]] {
        ((try? client.feishuGrantsList())?["grants"] as? [[String: Any]]) ?? []
    }

    func testTheAppHandsItsGrantsOverOnceAndMirrorsTheServers() throws {
        let coordinator = makeCoordinator()
        let chatGrant = FeishuCollaboratorGrant(granteeOpenID: alice, granteeName: "Alice", scope: .chat, chatID: "oc_team")
        coordinator.updatePreferences { $0.collaboratorGrants = [chatGrant] }
        let client = try startServer()
        defer { client.disconnect() }
        XCTAssertTrue(client.supportsFeishuGrants)
        FugueServerRuntime.shared = client
        coordinator.attachServerGrants(client: client)
        XCTAssertTrue(runLoop(until: 5) { self.serverGrants(client).count == 1 }, "the server took the app's grant")
        XCTAssertEqual(serverGrants(client).first?["granteeOpenID"] as? String, alice)
        XCTAssertTrue(runLoop(until: 5) { self.defaults.bool(forKey: FeishuBridgeCoordinator.grantsHandedToServerDefaultsKey) })

        // A grant the server made (a /grant in one of its topics) reaches the app's preferences.
        let bob = FeishuCollaboratorGrant(granteeOpenID: "ou_bob", granteeName: "Bob", scope: .global)
        let bobJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(bob))
        _ = try client.callRaw(method: "feishu.grants.apply", params: ["added": [bobJSON]])
        coordinator.refreshServerGrants(client: client)
        XCTAssertTrue(runLoop(until: 5) { coordinator.preferences.collaboratorGrants.count == 2 })

        // Settings revokes on the server, and the mirror does not send the grant back again.
        _ = try client.callRaw(method: "feishu.grants.revoke", params: ["id": chatGrant.id])
        coordinator.refreshServerGrants(client: client)
        XCTAssertTrue(runLoop(until: 5) { self.serverGrants(client).map { $0["id"] as? String } == [bob.id] })
        XCTAssertTrue(runLoop(until: 5) { coordinator.preferences.collaboratorGrants.map(\.id) == [bob.id] })
    }

    /// The server names a topic grant's terminal by its block.
    func testAServersPaneGrantNamesTheAppsPane() throws {
        let pane = UUID(uuidString: "6F1C3B2A-0D4E-4F5A-9B8C-7D6E5F4A3B2C")!
        let grant = FeishuCollaboratorGrant(granteeOpenID: alice, granteeName: "Alice", scope: .topic, chatID: "oc_team", rootMessageID: "om_root", paneID: pane)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(grant)) as? [String: Any])
        json["paneID"] = nil
        json["blockID"] = "block:6f1c3b2a-0d4e-4f5a-9b8c-7d6e5f4a3b2c"
        let taken = FeishuBridgeCoordinator.appGrant(fromServer: json)
        XCTAssertEqual(taken?.paneID, pane)
        XCTAssertEqual(taken?.id, grant.id)
        XCTAssertEqual(taken?.rootMessageID, "om_root")
    }
}
