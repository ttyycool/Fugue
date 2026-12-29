#if DEBUG
import AppKit
import XCTest
@testable import Fugue

final class DebugExecutionModeTests: XCTestCase {
    func testPassiveModeRequiresAnExplicitChannelAndRejectsConflictingModes() throws {
        XCTAssertThrowsError(try DebugExecutionMode(arguments: ["FugueDebug", "--debug-passive"]))
        XCTAssertThrowsError(try DebugExecutionMode(arguments: ["FugueDebug", "--debug-background"]))
        XCTAssertThrowsError(try DebugExecutionMode(arguments: ["FugueDebug", "--debug-socket", "/tmp/socket", "--debug-background", "--debug-passive"]))
        let passive = try DebugExecutionMode(arguments: ["FugueDebug", "--debug-socket", "/tmp/socket", "--debug-passive"])
        XCTAssertEqual(passive, .passive)
        XCTAssertEqual(passive.activationPolicy, .accessory)
        XCTAssertFalse(passive.allowsNativeInput)
        let background = try DebugExecutionMode(arguments: ["FugueDebug", "--debug-socket", "/tmp/socket", "--debug-background"])
        XCTAssertEqual(background.activationPolicy, .prohibited)
        XCTAssertFalse(background.allowsNativeInput)
        let ordinary = try DebugExecutionMode(arguments: ["FugueDebug"])
        XCTAssertEqual(ordinary, .interactive)
        XCTAssertEqual(ordinary.activationPolicy, .regular)
        XCTAssertTrue(ordinary.allowsNativeInput)
    }
}
#endif
