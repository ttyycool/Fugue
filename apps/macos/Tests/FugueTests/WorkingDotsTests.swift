import XCTest
import AppKit
@testable import Fugue

/// The working dots run on Core Animation; these pin the cycle to the look the SwiftUI timeline had.
@MainActor
final class WorkingDotsTests: XCTestCase {
    func testPausedDotsLightTheFirstDot() {
        XCTAssertEqual(WorkingDots.opacity(index: 0, phase: 0), 1, accuracy: 1e-9)
        XCTAssertEqual(WorkingDots.opacity(index: 1, phase: 0), 0.3, accuracy: 1e-9)
        XCTAssertEqual(WorkingDots.opacity(index: 2, phase: 0), 0.3, accuracy: 1e-9)
        let view = WorkingDotsView()
        XCTAssertEqual(view.dots.map(\.opacity), [1, 0.3, 0.3])
    }

    func testEachDotPeaksAThirdOfTheCycleAfterThePrevious() {
        for index in 0..<3 {
            XCTAssertEqual(WorkingDots.opacity(index: index, phase: Double(index) / 3), 1, accuracy: 1e-9)
        }
    }

    func testCycleRepeatsForeverInStepWithTheClock() throws {
        let now = Date(timeIntervalSinceReferenceDate: 100.35)
        let animation = WorkingDotsView.cycle(index: 1, now: now)
        XCTAssertEqual(animation.keyPath, "opacity")
        XCTAssertEqual(animation.duration, WorkingDots.period)
        XCTAssertEqual(animation.repeatCount, .infinity)
        XCTAssertFalse(animation.isRemovedOnCompletion)
        XCTAssertEqual(animation.timeOffset, 100.35.truncatingRemainder(dividingBy: 0.9), accuracy: 1e-9)
        let values = try XCTUnwrap(animation.values as? [Double])
        let times = try XCTUnwrap(animation.keyTimes).map(\.doubleValue)
        XCTAssertEqual(values.count, times.count)
        XCTAssertEqual(times.first, 0)
        XCTAssertEqual(times.last, 1)
        for (value, time) in zip(values, times) {
            XCTAssertEqual(value, WorkingDots.opacity(index: 1, phase: time), accuracy: 1e-9)
        }
    }

    func testPausingRemovesTheAnimationAndResumingAddsItBack() {
        let view = WorkingDotsView()
        let color = NSColor.red.cgColor
        view.update(color: color, animating: true)
        XCTAssertTrue(view.dots.allSatisfy { $0.animation(forKey: WorkingDotsView.animationKey) != nil })
        XCTAssertTrue(view.dots.allSatisfy { $0.backgroundColor == color })
        view.update(color: color, animating: false)
        XCTAssertTrue(view.dots.allSatisfy { $0.animation(forKey: WorkingDotsView.animationKey) == nil })
        view.update(color: color, animating: true)
        XCTAssertTrue(view.dots.allSatisfy { $0.animation(forKey: WorkingDotsView.animationKey) != nil })
    }

    func testDotsSitCentredAndIgnoreThePointer() {
        let view = WorkingDotsView(frame: NSRect(x: 0, y: 0, width: WorkingDots.width, height: 10))
        view.layout()
        XCTAssertEqual(view.dots.map(\.frame.minX), [0, 5.5, 11])
        XCTAssertTrue(view.dots.allSatisfy { $0.frame.minY == 3.5 && $0.frame.width == 3 })
        XCTAssertNil(view.hitTest(NSPoint(x: 7, y: 5)))
    }
}
