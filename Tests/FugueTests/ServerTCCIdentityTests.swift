import Darwin
import FugueServerSettingsKit
import FugueTestDefaults
import XCTest
@testable import Fugue

/// The Terminal app starts fugue-server as its own responsible process: the macOS privacy
/// permissions of programs in its terminals are the server's ("Fugue Server"), not Fugue.app's.
/// A scratch state directory and a staged self-contained server this test starts and stops;
/// nothing asks TCC or touches protected folders.
final class ServerTCCIdentityTests: XCTestCase {
    func testTheTerminalStartsTheServerAnsweringForItself() throws {
        try XCTSkipUnless(FugueServerSpawner.canDisclaimResponsibility, "this macOS has no responsibility disclaim")
        guard ProcessInfo.processInfo.environment.keys.allSatisfy({ !$0.hasPrefix("FUGUE_") }) else {
            throw XCTSkip("run with every FUGUE_* variable unset, so the scratch server inherits nothing of the user's Fugue")
        }
        guard let sourceBinary = TestServerBinary.firstBuilt()?.path else {
            throw XCTSkip("fugue-server binary not built yet")
        }
        let stateDir = URL(fileURLWithPath: "/tmp/fg-tcc-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: stateDir) }
        let stagedURL = try IsolatedTestServer.stage(
            from: URL(fileURLWithPath: sourceBinary),
            to: stateDir.appendingPathComponent("bin/fugue-server"),
            within: stateDir
        )
        let binary = try XCTUnwrap(FugueServerSpawner.realPath(stagedURL.path))
        let scope = IsolatedProcessScope(
            directory: stateDir,
            overrides: ["FUGUE_SERVER_BIN": binary, "FUGUE_CODEX_APP_SERVER": "0"]
        )
        defer { scope.restore() }
        let client = FugueServerClient(stateDirectory: stateDir)
        try client.connectOrLaunch()
        defer { client.disconnect() }
        let raw = try client.callRaw(method: "server.info", params: [:], timeout: 5)
        let info = try JSONSerialization.jsonObject(with: raw) as? [String: Any]
        let pid = try XCTUnwrap((info?["server_pid"] as? NSNumber)?.int32Value)
        defer {
            _ = try? client.callRaw(method: "server.shutdown", params: [:], timeout: 4)
            let deadline = Date().addingTimeInterval(6)
            while kill(pid, 0) == 0, Date() < deadline { usleep(50_000) }
            if kill(pid, 0) == 0 { kill(pid, SIGKILL) }
        }
        XCTAssertEqual(FugueServerSpawner.responsibleExecutable(of: pid), binary)
        XCTAssertNotEqual(FugueServerSpawner.responsibleExecutable(of: pid), FugueServerSpawner.responsibleExecutable(of: getpid()))
        XCTAssertEqual(getsid(pid), pid, "detached: its own session")
        XCTAssertTrue(FileManager.default.fileExists(atPath: stateDir.appendingPathComponent("server.log").path))
    }

    func testTheOnboardingBadgeReadsTheServersReport() {
        let mixed = ServerPermissionsDTO(platform: "macos", supported: true,
                                         permissions: ["accessibility": "granted", "screen_recording": "denied",
                                                       "full_disk_access": "denied", "automation": "unknown"])
        XCTAssertEqual(OnboardingPermissionsBadge.text(report: mixed, localScreenCapture: { true }), "Some granted")
        let all = ServerPermissionsDTO(platform: "macos", supported: true,
                                       permissions: ["accessibility": "granted", "screen_recording": "granted",
                                                     "full_disk_access": "granted", "automation": "unknown"])
        XCTAssertEqual(OnboardingPermissionsBadge.text(report: all, localScreenCapture: { false }), "All granted")
        let none = ServerPermissionsDTO(platform: "macos", supported: true,
                                        permissions: ["accessibility": "denied", "screen_recording": "denied",
                                                      "full_disk_access": "denied", "automation": "unknown"])
        XCTAssertEqual(OnboardingPermissionsBadge.text(report: none, localScreenCapture: { true }), "None granted yet",
                       "the server's answer wins over this app's own check")
        XCTAssertEqual(OnboardingPermissionsBadge.text(report: ServerPermissionsDTO(platform: "linux", supported: false, permissions: [:]),
                                                       localScreenCapture: { false }), "Not needed")
        // An older server, or none: this app's own check, as before.
        XCTAssertEqual(OnboardingPermissionsBadge.text(report: nil, localScreenCapture: { true }), "Some granted")
        XCTAssertEqual(OnboardingPermissionsBadge.text(report: nil, localScreenCapture: { false }), "None granted yet")
    }
}
