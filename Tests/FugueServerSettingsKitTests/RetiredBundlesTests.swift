import Darwin
import XCTest
import FugueUpdateKit

/// `RetiredBundles`: the copy of a Fugue.app an update replaces, kept for the processes still
/// running from it. These tests use fake bundles in a temporary directory and swap them the way
/// Sparkle does (`renamex_np(RENAME_SWAP)`, then delete the old one); no real update is installed.
final class RetiredBundlesTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-retired-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        _ = chmod(root.path, 0o755)
        try? FileManager.default.removeItem(at: root)
    }

    /// A bundle whose `Contents/MacOS/Host` runs (an ad-hoc signed copy of `sleep`), with a
    /// resource and a relative symbolic link like the real bundle's compatibility links.
    private func makeBundle(_ url: URL) throws {
        let macos = url.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
        let host = macos.appendingPathComponent("Host")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: host)
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", host.path]
        sign.standardError = FileHandle.nullDevice
        try sign.run()
        sign.waitUntilExit()
        XCTAssertEqual(sign.terminationStatus, 0)
        try Data("plist".utf8).write(to: url.appendingPathComponent("Contents/Info.plist"))
        try FileManager.default.createSymbolicLink(atPath: macos.appendingPathComponent("host-link").path, withDestinationPath: "Host")
    }

    private func run(_ executable: URL) throws -> Process {
        let process = Process()
        process.executableURL = executable
        process.arguments = ["300"]
        try process.run()
        addTeardownBlock { if process.isRunning { process.terminate() }; process.waitUntilExit() }
        return process
    }

    private func executablePath(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        return proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : nil
    }

    /// Replaces `app` the way Sparkle does: swap a new bundle in, delete the old one.
    private func replaceLikeSparkle(_ app: URL) throws {
        let staged = root.appendingPathComponent("update/Fugue.app", isDirectory: true)
        try makeBundle(staged)
        XCTAssertEqual(renamex_np(staged.path, app.path, UInt32(RENAME_SWAP)), 0, String(cString: strerror(errno)))
        try FileManager.default.removeItem(at: staged.deletingLastPathComponent())
    }

    private func real(_ url: URL) -> String {
        guard let resolved = realpath(url.path, nil) else { return url.path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    func testWithoutASnapshotTheRunningExecutableCannotBeNamedAfterAnUpdate() throws {
        let app = root.appendingPathComponent("Fugue.app", isDirectory: true)
        try makeBundle(app)
        let host = try run(app.appendingPathComponent("Contents/MacOS/Host"))
        try replaceLikeSparkle(app)
        XCTAssertNil(executablePath(of: host.processIdentifier),
                     "the failure the snapshot prevents: tccd cannot attribute this process's terminals")
    }

    func testASnapshotKeepsTheRunningExecutableNamedAfterAnUpdateDeletesTheOldBundle() throws {
        let app = root.appendingPathComponent("Fugue.app", isDirectory: true)
        try makeBundle(app)
        let host = try run(app.appendingPathComponent("Contents/MacOS/Host"))

        let snapshot = try XCTUnwrap(RetiredBundles.snapshot(app))
        XCTAssertEqual(snapshot.lastPathComponent, "Fugue.app")
        XCTAssertTrue(snapshot.deletingLastPathComponent().lastPathComponent.hasPrefix(RetiredBundles.directoryPrefix))
        XCTAssertEqual(snapshot.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL, root.standardizedFileURL)
        let original = try FileManager.default.attributesOfItem(atPath: app.appendingPathComponent("Contents/MacOS/Host").path)
        let linked = try FileManager.default.attributesOfItem(atPath: snapshot.appendingPathComponent("Contents/MacOS/Host").path)
        XCTAssertEqual(original[.systemFileNumber] as? Int, linked[.systemFileNumber] as? Int, "hard links, no copies")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: snapshot.appendingPathComponent("Contents/MacOS/host-link").path), "Host")

        try replaceLikeSparkle(app)
        let path = try XCTUnwrap(executablePath(of: host.processIdentifier), "the kernel must still name the executable")
        XCTAssertTrue(path.hasPrefix(real(snapshot) + "/"), path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))

        XCTAssertEqual(RetiredBundles.prune(beside: app), [], "still running from it")
        XCTAssertTrue(FileManager.default.fileExists(atPath: snapshot.path))
        host.terminate()
        host.waitUntilExit()
        XCTAssertEqual(RetiredBundles.prune(beside: app).map(\.lastPathComponent), [snapshot.deletingLastPathComponent().lastPathComponent])
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshot.deletingLastPathComponent().path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: app.appendingPathComponent("Contents/MacOS/Host").path), "the installed app stays")
    }

    /// Between the snapshot and the update's swap the kernel can still name the running executable
    /// by its original path: the snapshot holds the same file and is in use all the same.
    func testASnapshotIsInUseBeforeTheUpdateSwapsTheBundle() throws {
        let app = root.appendingPathComponent("Fugue.app", isDirectory: true)
        try makeBundle(app)
        let host = try run(app.appendingPathComponent("Contents/MacOS/Host"))
        let snapshot = try XCTUnwrap(RetiredBundles.snapshot(app))
        let original = real(app) + "/Contents/MacOS/Host"
        XCTAssertEqual(RetiredBundles.prune(beside: app, runningExecutables: { [original] }), [],
                       "named by the original path, the same file as the snapshot's")
        XCTAssertTrue(FileManager.default.fileExists(atPath: snapshot.path))
        host.terminate()
        host.waitUntilExit()
        XCTAssertEqual(RetiredBundles.prune(beside: app, runningExecutables: { [] }).count, 1)
    }

    func testPruneRemovesOnlyUnusedRetiredDirectoriesAndNothingWhenProcessesCannotBeListed() throws {
        let app = root.appendingPathComponent("Fugue.app", isDirectory: true)
        try makeBundle(app)
        let used = root.appendingPathComponent(".fugue-retired.used/Fugue.app/Contents/MacOS", isDirectory: true)
        let unused = root.appendingPathComponent(".fugue-retired.unused/Fugue.app", isDirectory: true)
        let unrelated = root.appendingPathComponent(".fugue-build-stage.abc/Fugue.app", isDirectory: true)
        for directory in [used, unused, unrelated] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let running = [real(used) + "/Host", real(app) + "/Contents/MacOS/Host"]

        XCTAssertEqual(RetiredBundles.prune(beside: app, runningExecutables: { nil }), [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: unused.path), "unknown processes: delete nothing")

        let removed = RetiredBundles.prune(beside: app, runningExecutables: { running })
        XCTAssertEqual(removed.map(\.lastPathComponent), [".fugue-retired.unused"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: used.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path), "only .fugue-retired.* directories")
        XCTAssertTrue(FileManager.default.fileExists(atPath: app.path))
    }

    func testAStoppedSnapshotLeavesNothingBehind() throws {
        let app = root.appendingPathComponent("Fugue.app", isDirectory: true)
        try makeBundle(app)
        var asked = 0
        XCTAssertNil(RetiredBundles.snapshot(app, isCancelled: { asked += 1; return asked > 2 }))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["Fugue.app"])
    }

    func testASnapshotThatCannotBeMadeLeavesNothingBehind() throws {
        let folder = root.appendingPathComponent("locked", isDirectory: true)
        let app = folder.appendingPathComponent("Fugue.app", isDirectory: true)
        try makeBundle(app)
        XCTAssertEqual(chmod(folder.path, 0o555), 0)
        defer { _ = chmod(folder.path, 0o755) }

        XCTAssertNil(RetiredBundles.snapshot(app), "the update goes on without one")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["Fugue.app"])
        XCTAssertNil(RetiredBundles.snapshot(root.appendingPathComponent("NotAnApp", isDirectory: true)))
    }
}
