import XCTest
@testable import Fugue

/// The debug app (`--debug-socket`) keeps its throwaway preferences out of ~/Library/Preferences.
final class DebugPreferencesSuiteTests: XCTestCase {
    func testTheDebugSuiteIsATemporaryFileAndOldOnesAreDeleted() throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("fugue-debug-defaults")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stale = folder.appendingPathComponent("fugue-debug-\(UUID().uuidString).plist")
        let recent = folder.appendingPathComponent("fugue-debug-\(UUID().uuidString).plist")
        for file in [stale, recent] { try Data("<plist/>".utf8).write(to: file) }
        defer { try? FileManager.default.removeItem(at: recent) }
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-2 * 86_400)], ofItemAtPath: stale.path)

        let suite = AppDelegate.throwawayDebugSuite()
        XCTAssertTrue(suite.hasPrefix(folder.path + "/fugue-debug-"), suite)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path), "a launch deletes suites older than a day")
        XCTAssertTrue(FileManager.default.fileExists(atPath: recent.path), "and keeps recent ones")
    }
}
