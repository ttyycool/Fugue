import XCTest
@testable import FugueServerSettingsKit

/// Telling the server (or app) an update put on disk from the one still running, in scratch
/// bundles: nothing here starts or asks a server.
final class InstallFreshnessTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-freshness-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: scratch)
        super.tearDown()
    }

    /// A Fugue.app as `scripts/build.sh` lays it out, as far as these lookups read it.
    @discardableResult
    private func makeInstall(named name: String = "Fugue.app", build: String, revision: String?) throws -> URL {
        let app = scratch.appendingPathComponent(name)
        let helper = app.appendingPathComponent(FugueInstall.helperRelativePath)
        let macOS = helper.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let server = macOS.appendingPathComponent("fugue-server")
        try Data("#!/bin/sh\n".utf8).write(to: server)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: server.path)
        try writeInfo(["CFBundleVersion": build], to: app)
        var helperInfo: [String: Any] = ["CFBundleVersion": build]
        if let revision { helperInfo["FugueServerRevision"] = revision }
        try writeInfo(helperInfo, to: helper)
        return app
    }

    private func writeInfo(_ info: [String: Any], to bundle: URL) throws {
        let contents = bundle.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))
    }

    func testTheInstallSaysWhichServerItCarries() throws {
        let app = try makeInstall(build: "777", revision: "1a2b3c4d5e6f")
        let installed = try XCTUnwrap(FugueInstall.installedServer(in: app))
        XCTAssertEqual(installed.build, "777")
        XCTAssertEqual(installed.revision, "1a2b3c4d5e6f")
        XCTAssertEqual(installed.executable, FugueServerSpawner.realPath(
            app.appendingPathComponent(FugueInstall.helperRelativePath + "/Contents/MacOS/fugue-server").path))
        XCTAssertNil(FugueInstall.installedServer(in: scratch.appendingPathComponent("Missing.app")))
    }

    func testTheSameRevisionFromTheSameInstallIsCurrentWhateverTheBuildNumber() throws {
        let app = try makeInstall(build: "778", revision: "aaaa")
        let installed = try XCTUnwrap(FugueInstall.installedServer(in: app))
        // Started from build 777, whose server was the same binary: an update that touched only
        // the apps asks for no server restart.
        let running = ServerBuildIdentity(build: "777", revision: "aaaa", executable: installed.executable)
        XCTAssertEqual(ServerFreshness.evaluate(running: running, reportsIdentity: true, installed: installed), .current)
    }

    func testAnotherRevisionOnDiskMakesTheRunningServerStale() throws {
        let app = try makeInstall(build: "778", revision: "bbbb")
        let installed = try XCTUnwrap(FugueInstall.installedServer(in: app))
        let running = ServerBuildIdentity(build: "777", revision: "aaaa", executable: installed.executable)
        XCTAssertEqual(ServerFreshness.evaluate(running: running, reportsIdentity: true, installed: installed),
                       .stale(running: running, installed: installed))
        // A server that started from a bundle without a revision is not the install's either.
        let unnamed = ServerBuildIdentity(build: "700", revision: nil, executable: installed.executable)
        XCTAssertTrue(ServerFreshness.evaluate(running: unnamed, reportsIdentity: true, installed: installed).isStale)
    }

    func testAServerFromBeforeItReportedItsBuildIsStale() throws {
        let app = try makeInstall(build: "778", revision: "bbbb")
        let installed = try XCTUnwrap(FugueInstall.installedServer(in: app))
        XCTAssertTrue(ServerFreshness.evaluate(running: ServerBuildIdentity(), reportsIdentity: false, installed: installed).isStale)
    }

    func testAnotherInstallsServerIsLeftAlone() throws {
        let app = try makeInstall(build: "778", revision: "bbbb")
        let other = try makeInstall(named: "FugueQA.app", build: "790", revision: "cccc")
        let installed = try XCTUnwrap(FugueInstall.installedServer(in: app))
        let running = try XCTUnwrap(FugueInstall.installedServer(in: other))
        XCTAssertEqual(ServerFreshness.evaluate(running: running, reportsIdentity: true, installed: installed),
                       .foreign(executable: try XCTUnwrap(running.executable)))
    }

    func testNothingIsComparedOutsideAnInstall() throws {
        let running = ServerBuildIdentity(build: "777", revision: "aaaa", executable: "/somewhere/fugue-server")
        XCTAssertEqual(ServerFreshness.evaluate(running: running, reportsIdentity: true, installed: nil), .unknown)
        // An install built without a revision (an older build script) compares nothing.
        let app = try makeInstall(build: "700", revision: nil)
        XCTAssertEqual(ServerFreshness.evaluate(running: running, reportsIdentity: true,
                                                installed: FugueInstall.installedServer(in: app)), .unknown)
        // A server that reports its build but runs from no known place (cargo's target directory).
        let fresh = try makeInstall(named: "Fresh.app", build: "778", revision: "bbbb")
        XCTAssertEqual(ServerFreshness.evaluate(running: ServerBuildIdentity(), reportsIdentity: true,
                                                installed: FugueInstall.installedServer(in: fresh)), .unknown)
    }

    func testServerInfoDecodesItsBuildAndComparesItWithTheInstall() throws {
        let app = try makeInstall(build: "778", revision: "bbbb")
        let binary = try XCTUnwrap(FugueInstall.installedServer(in: app)?.executable)
        let json = """
        {"version": "0.1.0", "features": ["build_identity.v1"], "build": "777", "revision": "aaaa", "executable": "\(binary)"}
        """
        let info = try JSONDecoder().decode(ServerInfoDTO.self, from: Data(json.utf8))
        XCTAssertTrue(info.reportsBuildIdentity)
        XCTAssertEqual(info.buildIdentity, ServerBuildIdentity(build: "777", revision: "aaaa", executable: binary))
        XCTAssertTrue(info.freshness(against: app).isStale)
        XCTAssertEqual(info.freshness(against: nil), .unknown)
        // An older server's answer: no feature, no fields.
        let old = try JSONDecoder().decode(ServerInfoDTO.self, from: Data(#"{"version": "0.1.0"}"#.utf8))
        XCTAssertFalse(old.reportsBuildIdentity)
        XCTAssertTrue(old.freshness(against: app).isStale)
    }

    func testTheBuildOnDiskIsReadFreshEachTime() throws {
        let app = try makeInstall(build: "777", revision: "aaaa")
        XCTAssertEqual(FugueInstall.buildOnDisk(of: app), "777")
        try writeInfo(["CFBundleVersion": "778"], to: app)
        XCTAssertEqual(FugueInstall.buildOnDisk(of: app), "778")
        // While an update is replacing the bundle there is nothing to read: not "replaced".
        try FileManager.default.removeItem(at: app.appendingPathComponent("Contents/Info.plist"))
        XCTAssertNil(FugueInstall.buildOnDisk(of: app))
        XCTAssertTrue(RunningBuild(running: "777", onDisk: "778").isReplaced)
        XCTAssertFalse(RunningBuild(running: "777", onDisk: "777").isReplaced)
    }
}
