import Foundation
import XCTest
@testable import Fugue
import FugueControlProtocol

/// How Fugue starts `fugue-server`: in the default runtime directory the server keeps its
/// settings in `~/Library/Application Support/Fugue/server` (they survive a reboot); any other
/// state directory is passed on and holds everything.
final class ServerLaunchArgumentsTests: XCTestCase {
    func testTheDefaultRuntimeDirectoryIsLeftToTheServer() {
        let args = FugueServerClient.launchArguments(
            stateDirectory: URL(fileURLWithPath: "/tmp/fugue-501", isDirectory: true),
            socketPath: "/tmp/fugue-501/server.sock",
            controlSocketPath: "/tmp/fugue-501/control.sock",
            shellIntegrationDir: "/Applications/Fugue.app/Contents/Resources/shell",
            defaultRuntimeDirectory: "/tmp/fugue-501"
        )
        XCTAssertEqual(args, [
            "--socket", "/tmp/fugue-501/server.sock",
            "--control-socket", "/tmp/fugue-501/control.sock",
            "--shell-integration-dir", "/Applications/Fugue.app/Contents/Resources/shell",
        ])
    }

    func testTheDefaultDirectoryMatchesThroughTmpSymlinkAndTrailingSlash() {
        // `/tmp` is a symlink to `/private/tmp` on macOS.
        XCTAssertTrue(FugueServerClient.isSameDirectory("/private/tmp/fugue-501/", "/tmp/fugue-501"))
        let args = FugueServerClient.launchArguments(
            stateDirectory: URL(fileURLWithPath: "/private/tmp/fugue-501", isDirectory: true),
            socketPath: "/private/tmp/fugue-501/server.sock",
            controlSocketPath: "/private/tmp/fugue-501/control.sock",
            shellIntegrationDir: nil,
            defaultRuntimeDirectory: "/tmp/fugue-501"
        )
        XCTAssertFalse(args.contains("--state-dir"))
    }

    func testAnOverrideKeepsEverythingInItsOwnDirectory() {
        let dev = URL(fileURLWithPath: "/Users/me/Library/Application Support/Fugue Dev", isDirectory: true)
        let args = FugueServerClient.launchArguments(
            stateDirectory: dev,
            socketPath: dev.appendingPathComponent("server.sock").path,
            controlSocketPath: dev.appendingPathComponent("control.sock").path,
            shellIntegrationDir: "",
            defaultRuntimeDirectory: "/tmp/fugue-501"
        )
        XCTAssertEqual(Array(args.prefix(2)), ["--state-dir", dev.path])
        XCTAssertFalse(args.contains("--shell-integration-dir"))
    }

    func testTheRealDefaultIsTheControlSocketDirectory() {
        XCTAssertEqual(LocalControlSocket.directory, "/tmp/fugue-\(getuid())")
        let args = FugueServerClient.launchArguments(
            stateDirectory: URL(fileURLWithPath: LocalControlSocket.directory, isDirectory: true),
            socketPath: "s",
            controlSocketPath: "c",
            shellIntegrationDir: nil
        )
        XCTAssertEqual(args, ["--socket", "s", "--control-socket", "c"])
    }
}
