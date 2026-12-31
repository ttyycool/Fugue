import CryptoKit
import Foundation
import XCTest
@testable import Fugue

final class FugueDiagnosticsTests: XCTestCase {
    func testGPUUsageSamplerRunsOffMainThreadAndStopsOnDeinit() {
        let lock = NSLock()
        var readCount = 0
        var readOnMainThread = false
        var tick: UInt64 = 0
        let pid = getpid()

        let reader: () -> [Int32: (name: String, time: UInt64)] = {
            lock.lock()
            defer { lock.unlock() }
            readCount += 1
            if Thread.isMainThread { readOnMainThread = true }
            tick += 20_000_000
            return [
                pid: ("Fugue", tick),
                999_999: ("WindowServer", tick / 2)
            ]
        }

        let sampler = GPUUsageSampler(interval: 0.03, reader: reader)
        XCTAssertFalse(sampler.isSampling)
        sampler.start()
        XCTAssertTrue(sampler.isSampling)

        let sampled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !sampler.history.isEmpty }, object: nil)
        wait(for: [sampled], timeout: 2)

        sampler.stop()
        XCTAssertFalse(sampler.isSampling)

        lock.lock()
        let sawMain = readOnMainThread
        lock.unlock()
        XCTAssertFalse(sawMain, "IOKit GPU sampling must run off the main thread")
        XCTAssertGreaterThan(sampler.fugue.now, 0)
        XCTAssertGreaterThan(sampler.windowServer.now, 0)

        // Verify deinit stops the timer even if stop() was never called explicitly.
        var deinitReads = 0
        autoreleasepool {
            let ephemeral = GPUUsageSampler(interval: 0.02) {
                lock.lock()
                deinitReads += 1
                lock.unlock()
                return [:]
            }
            ephemeral.start()
            let firstRead = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                lock.lock()
                defer { lock.unlock() }
                return deinitReads >= 1
            }, object: nil)
            wait(for: [firstRead], timeout: 2)
        }

        RunLoop.main.run(until: Date().addingTimeInterval(0.06))
        lock.lock()
        let countAfterDeinit = deinitReads
        lock.unlock()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        lock.lock()
        let countLater = deinitReads
        lock.unlock()
        XCTAssertEqual(countLater, countAfterDeinit, "deinit must stop the GPU sampling timer")
    }

    func testExecutableDigestComputesOffMainThreadAndCachesResult() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-digest-" + UUID().uuidString)
        let payload = Data("fugue-diagnostics-binary-digest-test".utf8)
        try payload.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        let expected = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        XCTAssertNil(FugueExecutableDigest.cached(for: file))

        let loaded = expectation(description: "digest computed asynchronously")
        var delivered: String?
        var callbackOnMain = false
        FugueExecutableDigest.load(for: file) { digest in
            delivered = digest
            callbackOnMain = Thread.isMainThread
            loaded.fulfill()
        }
        wait(for: [loaded], timeout: 2)

        XCTAssertTrue(callbackOnMain)
        XCTAssertEqual(delivered, expected)
        XCTAssertEqual(FugueExecutableDigest.cached(for: file), expected)

        // Once cached, subsequent loads serve the cached digest without re-reading disk.
        try FileManager.default.removeItem(at: file)
        var cachedResult: String?
        FugueExecutableDigest.load(for: file) { cachedResult = $0 }
        XCTAssertEqual(cachedResult, expected)
    }

    func testDiagnosticsExporterRedactsSecretsAndHomePaths() {
        let fakeHome = "/Users/alice"
        let notes = """
        API_TOKEN=placeholder_secret_value
        path=\(fakeHome)/workspace/project
        """
        let report = FugueDiagnosticsExporter.buildRedactedReport(
            endpoint: "\(fakeHome)/Library/Application Support/Fugue/fugue.sock",
            executableDigest: "abc123",
            includeSystemLogs: false,
            additionalNotes: notes
        )
        let redacted = FugueDiagnosticsExporter.redact(report, homeDirectory: fakeHome)
        XCTAssertTrue(redacted.contains("# Fugue Diagnostics Report (Redacted)"))
        XCTAssertTrue(redacted.contains("Executable SHA-256: abc123"))
        XCTAssertFalse(redacted.contains("placeholder_secret_value"))
        XCTAssertFalse(redacted.contains(fakeHome))
        XCTAssertTrue(redacted.contains("~/workspace/project"))
    }
}
