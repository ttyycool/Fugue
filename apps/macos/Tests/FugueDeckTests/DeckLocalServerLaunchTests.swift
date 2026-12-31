import Foundation
import XCTest
@testable import FugueDeck

/// How Deck starts `fugue-server` when nothing answers: as Fugue does, the default runtime
/// directory is left to the server (settings in `~/Library/Application Support/Fugue/server`),
/// and a `FUGUE_STATE_DIR` elsewhere is passed on.
final class DeckLocalServerLaunchTests: XCTestCase {
    func testTheDefaultRuntimeDirectoryIsLeftToTheServer() {
        XCTAssertEqual(DeckServerClient.localServerArguments(stateDir: "/tmp/fugue-501", defaultRuntimeDir: "/tmp/fugue-501"), [])
        XCTAssertEqual(DeckServerClient.localServerArguments(stateDir: "/private/tmp/fugue-501/", defaultRuntimeDir: "/tmp/fugue-501"), [])
        XCTAssertEqual(DeckServerClient.localServerArguments(stateDir: "/tmp/fugue-\(getuid())"), [])
    }

    func testAnotherStateDirectoryIsPassedOn() {
        let dev = "/Users/me/Library/Application Support/Fugue Dev"
        XCTAssertEqual(
            DeckServerClient.localServerArguments(stateDir: dev, defaultRuntimeDir: "/tmp/fugue-501"),
            ["--state-dir", dev]
        )
    }

    func testTheSocketIsStillLookedForInTheRuntimeDirectory() throws {
        guard ProcessInfo.processInfo.environment["FUGUE_SERVER_SOCKET"] == nil,
              ProcessInfo.processInfo.environment["FUGUE_STATE_DIR"] == nil else {
            throw XCTSkip("the environment names a server")
        }
        XCTAssertEqual(DeckServerClient.defaultLocalStateDir(), "/tmp/fugue-\(getuid())")
    }
}
