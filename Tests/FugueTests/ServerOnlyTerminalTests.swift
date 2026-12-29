import XCTest
@testable import Fugue
import FugueTestDefaults

/// Release builds run terminals only in fugue-server (`FugueServerRuntime.allowsLocalPTY`):
/// without a server nothing falls back to a local PTY, and the app says why and offers to retry.
/// Tests run the Release policy through `localPTYAllowedForTesting`; under XCTest no server is
/// started, so every path here sees "no server".
final class ServerOnlyTerminalTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!
    private var unavailableCalls = 0

    override func setUp() {
        super.setUp()
        suite = TestDefaults.name("ServerOnlyTerminalTests." + UUID().uuidString)
        defaults = TestDefaults.suite(suite)
        unavailableCalls = 0
        FugueServerRuntime.localPTYAllowedForTesting = false
        FugueServerRuntime.onUnavailable = { [weak self] in self?.unavailableCalls += 1 }
    }

    override func tearDown() {
        FugueServerRuntime.localPTYAllowedForTesting = nil
        FugueServerRuntime.onUnavailable = nil
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    func testDebugBuildsKeepLocalPTYsAndReleasePolicyRefusesThem() {
        FugueServerRuntime.localPTYAllowedForTesting = nil
        XCTAssertTrue(FugueServerRuntime.allowsLocalPTY, "Debug builds (Fugue Dev) keep their local PTYs")
        FugueServerRuntime.localPTYAllowedForTesting = false
        XCTAssertFalse(FugueServerRuntime.allowsLocalPTY)
        XCTAssertFalse(FugueServerRuntime.isLocalPTYForced, "FUGUE_USE_LOCAL_PTY cannot bring local PTYs back")
    }

    func testNoLocalTabOrSplitWithoutAServer() {
        let model = WorkspaceModel(cwd: NSTemporaryDirectory(), defaults: defaults, startShell: true)
        defer { model.closeAll() }
        XCTAssertTrue(model.tabs.isEmpty, "the first tab would be a local PTY")
        XCTAssertNil(model.newTab())
        XCTAssertTrue(model.tabs.isEmpty)
        XCTAssertEqual(model.error, FugueServerRuntime.unavailableMessage)
        XCTAssertGreaterThanOrEqual(unavailableCalls, 2, "each refused terminal offers to start the server")
    }

    func testARemoteHostsSessionNamesItsHostInsteadOfThisMacsServer() {
        let client = FugueServerClient(remoteHostID: UUID(), remoteHostName: "devbox")
        let model = WorkspaceModel(cwd: NSTemporaryDirectory(), defaults: defaults, startShell: false, serverClient: client)
        defer { model.closeAll() }
        XCTAssertNil(model.newTab(), "a disconnected remote session opens no local tab")
        XCTAssertEqual(model.error, L(format: "%@ is not connected.", "devbox"))
        XCTAssertEqual(unavailableCalls, 0, "this Mac's server is not the problem")
    }

    @MainActor
    func testNoWindowAndNoRestoreWithoutAServer() throws {
        SessionRestore.setEnabled(true, defaults: defaults)
        let home = NSTemporaryDirectory()
        let snapshot = SessionRestoreSnapshot(windows: [.init(frame: nil, sessions: [
            .init(name: "kept", cwd: home, tabs: [.init(label: nil, layout: .pane(.init(cwd: home, label: nil, agent: nil)), floating: [], focusedPane: 0)], selectedTab: 0)
        ], activeSession: 0)])
        SessionRestore.save(snapshot, to: defaults)
        let saved = defaults.data(forKey: SessionRestore.snapshotKey)

        let delegate = AppDelegate()
        delegate.preferencesOverride = defaults
        defer { for window in Array(delegate.windows) { window.close() } }
        XCTAssertNil(delegate.createWorkspaceWindow(directory: home))
        XCTAssertEqual(unavailableCalls, 1)
        XCTAssertTrue(delegate.windows.isEmpty)
        XCTAssertFalse(delegate.restoreSavedSessions())
        XCTAssertEqual(delegate.restoreSessions(snapshot), 0)
        XCTAssertTrue(delegate.windows.isEmpty)
        XCTAssertEqual(defaults.data(forKey: SessionRestore.snapshotKey), saved, "the snapshot waits for the server")
    }

    @MainActor
    func testFeishuIsNotTakenOverByTheAppWithoutAServer() async throws {
        final class CountingTransport: FeishuLongConnectionTransport, @unchecked Sendable {
            var onStateChange: (@Sendable (FeishuConnectionState) -> Void)?
            var onInboundEvent: (@Sendable (FeishuInboundEvent) async -> [String: Any]?)?
            var startedCount = 0
            func start(preferences: FeishuBridgePreferences) { startedCount += 1 }
            func stop() {}
        }
        let transport = CountingTransport()
        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: MockFeishuMessaging(), transport: transport, modelsProvider: { [] })
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true, appID: "cli_mock", appSecret: "sec_mock", targetID: "ou_owner",
            receiveIDType: .openID, ownerOpenID: "ou_owner"
        ))
        coordinator.startIfEnabled()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(transport.startedCount, 0, "fugue-server holds the Feishu connection; the app waits for it")
        XCTAssertEqual(coordinator.connectionState, .disconnected)

        // Debug builds without a server still run Feishu in the app, as before.
        FugueServerRuntime.localPTYAllowedForTesting = nil
        coordinator.startIfEnabled()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(transport.startedCount, 1)
        coordinator.stop()
    }
}
