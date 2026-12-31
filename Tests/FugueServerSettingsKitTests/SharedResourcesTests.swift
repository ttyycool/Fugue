import XCTest
@testable import FugueSettingsUI

/// Where the apps find the files every client reads.
final class SharedResourcesTests: XCTestCase {
    /// Fugue Agents and Fugue Server have no copy of their own: they read the Fugue.app they are
    /// in, whose translation file stands beside the bundle (`scripts/build.sh`).
    func testAppsInsideFugueReadItsFiles() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("shared-resources-\(UUID().uuidString)", isDirectory: true)
        defer { try? files.removeItem(at: root) }
        let app = root.appendingPathComponent("Fugue.app")
        let bundle = app.appendingPathComponent("Contents/Resources/Fugue_Fugue.bundle")
        try files.createDirectory(at: bundle.appendingPathComponent("Tables"), withIntermediateDirectories: true)
        let strings = app.appendingPathComponent("Contents/Resources/zh-Hans.lproj/Localizable.strings")
        try files.createDirectory(at: strings.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "\"New Tab\" = \"新建标签页\";\n".write(to: strings, atomically: true, encoding: .utf8)

        for inside in ["", "Contents/Applications/Fugue Agents.app", "Contents/Helpers/Fugue Server.app"] {
            let from = inside.isEmpty ? app : app.appendingPathComponent(inside)
            try files.createDirectory(at: from, withIntermediateDirectories: true)
            let found = try XCTUnwrap(SharedResources.packagedBundle(around: from), inside)
            XCTAssertEqual(found.bundleURL.resolvingSymlinksInPath().path, bundle.resolvingSymlinksInPath().path)
            XCTAssertEqual(SharedResources.chineseStringsURL(in: found)?.resolvingSymlinksInPath().path, strings.resolvingSymlinksInPath().path)
        }
        XCTAssertNil(SharedResources.packagedBundle(around: root.appendingPathComponent("Other.app")))
    }

    func testTheBuildsFilesAreFound() throws {
        XCTAssertNotNil(SharedResources.bundle)
        XCTAssertGreaterThan(SharedResources.chinese.count, 3000)
        XCTAssertFalse(SettingsSearchRecord.all.isEmpty)
        XCTAssertNil(SharedResources.table("no-such-table", as: [String].self))
    }
}
