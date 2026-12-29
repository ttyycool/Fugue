import FugueTestDefaults
import XCTest

/// Tests keep their UserDefaults suites out of ~/Library/Preferences (see `TestDefaults`).
final class TestDefaultsGuardTests: XCTestCase {
    private static let testsRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

    /// A suite opened by a bare name would leave a file in ~/Library/Preferences on every run again.
    func testNoTestOpensASuiteOutsideTestDefaults() throws {
        let needle = "UserDefaults" + "(suiteName:"
        let helper = Self.testsRoot.appendingPathComponent("FugueTestDefaults").path + "/"
        var offenders: [String] = []
        let files = try XCTUnwrap(FileManager.default.enumerator(at: Self.testsRoot, includingPropertiesForKeys: nil))
        for case let url as URL in files where url.pathExtension == "swift" && !url.path.hasPrefix(helper) {
            let text = try String(contentsOf: url, encoding: .utf8)
            for (index, line) in text.components(separatedBy: "\n").enumerated() where line.contains(needle) {
                offenders.append("\(url.path.dropFirst(Self.testsRoot.path.count + 1)):\(index + 1)")
            }
        }
        XCTAssertEqual(offenders, [], "Open test suites with TestDefaults.suite(TestDefaults.name(...)) or TestDefaults.make(_:)")
    }

    func testSuitesAreFilesOfThisProcessAndKeepTheirValuesWhenReopened() throws {
        let name = TestDefaults.uniqueName("fugue-test-defaults-guard")
        XCTAssertTrue(name.hasPrefix(TestDefaults.directory + "/"))
        XCTAssertEqual(TestDefaults.name(name), name, "a name can go through name(_:) twice")
        let defaults = try XCTUnwrap(TestDefaults.suite(name))
        defaults.set("kept", forKey: "value")
        XCTAssertTrue(defaults.synchronize())
        XCTAssertEqual(TestDefaults.suite(name)?.string(forKey: "value"), "kept", "the next launch reads what was saved")
        XCTAssertTrue(FileManager.default.fileExists(atPath: name + ".plist"))
        // cfprefsd writes under the account's home, whatever HOME a test sets.
        let home = try XCTUnwrap(getpwuid(getuid())?.pointee.pw_dir.map { String(cString: $0) })
        let preferences = URL(fileURLWithPath: home).appendingPathComponent("Library/Preferences")
        let bare = URL(fileURLWithPath: name).lastPathComponent
        XCTAssertFalse(FileManager.default.fileExists(atPath: preferences.appendingPathComponent(bare + ".plist").path))
        defaults.removePersistentDomain(forName: name)
        XCTAssertNil(TestDefaults.suite(name)?.string(forKey: "value"))
    }
}
