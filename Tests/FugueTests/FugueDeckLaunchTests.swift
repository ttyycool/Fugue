import XCTest
@testable import Fugue

/// Fugue opens the Fugue Agents that ships inside it before any other copy.
final class FugueDeckLaunchTests: XCTestCase {
    func testTheEmbeddedDeckWins() throws {
        let app = FileManager.default.temporaryDirectory.appendingPathComponent("FugueDeckLaunch-\(UUID().uuidString).app")
        let deck = app.appendingPathComponent("Contents/Applications/Fugue Agents.app")
        try FileManager.default.createDirectory(at: deck, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: app) }
        XCTAssertEqual(AppDelegate.fugueDeckURL(bundleURL: app)?.standardizedFileURL, deck.standardizedFileURL)
    }

    /// An install from before the rename carries it as "Fugue Deck.app"; the new name wins when
    /// both are there.
    func testTheOldEmbeddedNameIsAFallback() throws {
        let app = FileManager.default.temporaryDirectory.appendingPathComponent("FugueDeckLaunch-\(UUID().uuidString).app")
        defer { try? FileManager.default.removeItem(at: app) }
        let old = app.appendingPathComponent("Contents/Applications/Fugue Deck.app")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        XCTAssertEqual(AppDelegate.fugueDeckURL(bundleURL: app)?.standardizedFileURL, old.standardizedFileURL)
        let new = app.appendingPathComponent("Contents/Applications/Fugue Agents.app")
        try FileManager.default.createDirectory(at: new, withIntermediateDirectories: true)
        XCTAssertEqual(AppDelegate.fugueDeckURL(bundleURL: app)?.standardizedFileURL, new.standardizedFileURL)
    }
}
