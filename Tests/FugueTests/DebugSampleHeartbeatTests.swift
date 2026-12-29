#if DEBUG
import Foundation
import XCTest
@testable import Fugue

final class DebugSampleHeartbeatTests: XCTestCase {
    func testHeartbeatRunsWithoutServicingMainQueueAndStopsRecording() throws {
        let clock = DebugSampleHeartbeat(start: ProcessInfo.processInfo.systemUptime, interval: 0.01)
        // The current thread does not service AppKit or the main queue here.
        Thread.sleep(forTimeInterval: 0.08)
        let first = clock.stop()
        let times = try XCTUnwrap(first["elapsed"] as? [Double])
        XCTAssertGreaterThanOrEqual(times.count, 2)
        XCTAssertEqual(times, times.sorted())
        XCTAssertTrue(times.allSatisfy { $0 > 0 })
        Thread.sleep(forTimeInterval: 0.03)
        let second = clock.stop()
        XCTAssertEqual(try XCTUnwrap(second["elapsed"] as? [Double]), times)
        XCTAssertEqual(first["maxCallbackGap"] as? Double, second["maxCallbackGap"] as? Double)
    }
}
#endif
