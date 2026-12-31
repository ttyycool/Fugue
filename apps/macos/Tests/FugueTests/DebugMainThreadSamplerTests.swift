import AppKit
import XCTest
@testable import Fugue

final class DebugMainThreadSamplerTests:XCTestCase {
    func testSamplerReadsTheBlockedMainThreadWithoutSuspendingIt() throws {
        XCTAssertTrue(Thread.isMainThread)
        let sampler=DebugMainThreadSampler(start:ProcessInfo.processInfo.systemUptime)
        Thread.sleep(forTimeInterval:0.24)
        let report=sampler.stop()
        XCTAssertEqual(report["threadSuspended"]as?Bool,false)
        let samples=try XCTUnwrap(report["samples"]as?[[String:Any]])
        XCTAssertFalse(samples.isEmpty)
        let frames=try XCTUnwrap(samples.first?["frames"]as?[[String:Any]])
        XCTAssertGreaterThan(frames.count,2)
        XCTAssertTrue(frames.contains{!($0["image"]as?String ?? "").isEmpty},"Resolve symbols from the sampled process without external symbolication")
        XCTAssertTrue(frames.contains{($0["symbol"]as?String ?? "").localizedCaseInsensitiveContains("sleep") || ($0["symbol"]as?String ?? "").contains("semwait")},"The sample must identify the blocked main-thread sleep, not the worker's stack: \(frames)")
    }
}
