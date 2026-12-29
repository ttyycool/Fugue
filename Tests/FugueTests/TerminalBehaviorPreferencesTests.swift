import AppKit
import CTerminal
import XCTest
@testable import Fugue
import FugueTestDefaults

final class TerminalBehaviorPreferencesTests: XCTestCase {
    override func setUp() { super.setUp(); _ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited) }
    func testOptionsAndIntervalsMatchTheRecordedSourceMeasurements() throws {
        struct Reference: Decodable {
            let cursorStyles: [String], blinkSpeeds: [String], applicationLinkPolicies: [String]
            let presetMilliseconds: [String: Double]
        }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "reference-terminal-behavior-1696", withExtension: "json", subdirectory: "Fixtures"))
        let reference = try JSONDecoder().decode(Reference.self, from: Data(contentsOf: url))
        XCTAssertEqual(TerminalCursorStyle.allCases.map(\.label), reference.cursorStyles)
        XCTAssertEqual(TerminalBlinkSpeed.allCases.map(\.label), reference.blinkSpeeds)
        XCTAssertEqual(ApplicationLinkPolicy.allCases.map(\.label), reference.applicationLinkPolicies)
        for (name, milliseconds) in reference.presetMilliseconds {
            XCTAssertEqual(TerminalBlinkSpeed(rawValue: name)?.presetMilliseconds, milliseconds)
        }
    }
    func testPersistedBehaviorSynchronizesNormalizesAndRejectsClosedModelWrites() throws {
        let name = TestDefaults.name("fugue-behavior-" + UUID().uuidString), defaults = try XCTUnwrap(TestDefaults.suite(name))
        defer { defaults.removeTestSuite(named: name) }
        let first = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let second = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { first.closeAll(); second.closeAll() }
        first.terminalBehavior.cursor.style = .bar
        first.terminalBehavior.cursor.blinkSpeed = .fast
        XCTAssertEqual(first.terminalBehavior.cursor.blinkIntervalMilliseconds, 250)
        first.terminalBehavior.cursor.blinkSpeed = .custom
        XCTAssertEqual(first.terminalBehavior.cursor.blinkIntervalMilliseconds, 250, "Custom starts at the previous preset, as observed in the reference app")
        first.terminalBehavior.cursor.blinkIntervalMilliseconds = 725
        first.terminalBehavior.applicationLinks = .neverOpen
        RunLoop.main.run(until: Date().addingTimeInterval(0.04))
        XCTAssertEqual(second.terminalBehavior, first.terminalBehavior)
        XCTAssertEqual(TerminalBehaviorPreferences.load(defaults), first.terminalBehavior)
        let saved = defaults.data(forKey: "terminalBehavior")
        first.closeAll(); first.terminalBehavior.applicationLinks = .alwaysOpen
        XCTAssertEqual(defaults.data(forKey: "terminalBehavior"), saved)
        defaults.set(Data("{\"format\":\"unknown\"}".utf8), forKey: "terminalBehavior")
        XCTAssertEqual(TerminalBehaviorPreferences.load(defaults), .standard)
        var custom = TerminalCursorPreferences.standard
        custom.blinkSpeed = .custom; custom.blinkIntervalMilliseconds = .nan
        XCTAssertEqual(custom.normalized().blinkIntervalMilliseconds, 500)
        custom.blinkIntervalMilliseconds = -1
        XCTAssertEqual(custom.normalized().blinkIntervalMilliseconds, 1)
    }
    func testConfiguredDefaultsRespectExplicitProgramRequestsUntilDefaultOrReset() throws {
        let terminal = try XCTUnwrap(tc_terminal_new(10, 3)); defer { tc_terminal_free(terminal) }
        func write(_ text: String) { let data = Array(text.utf8); tc_terminal_write(terminal, data, data.count) }
        func cursor() -> TCCursor { var value = TCCursor(); XCTAssertTrue(tc_terminal_cursor(terminal, &value)); return value }
        XCTAssertTrue(tc_terminal_cursor_defaults(terminal, 0, true))
        XCTAssertEqual(cursor().style, 0); XCTAssertTrue(cursor().blinking)
        write("\u{1b}[4 q")
        XCTAssertTrue(tc_terminal_cursor_defaults(terminal, 1, true))
        XCTAssertEqual(cursor().style, 2); XCTAssertFalse(cursor().blinking)
        write("\u{1b}[0 q")
        XCTAssertEqual(cursor().style, 1); XCTAssertTrue(cursor().blinking)
        write("\u{1b}[6 q"); tc_terminal_reset(terminal)
        XCTAssertEqual(cursor().style, 1); XCTAssertTrue(cursor().blinking)
        XCTAssertFalse(tc_terminal_cursor_defaults(terminal, 9, true))
    }
    func testForceShapeAndOffDoNotEraseVisibilityColorOrLatestProgramAppearance() throws {
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh"); defer { pane.close() }
        let view = TerminalView(pane: pane)
        var preferences = TerminalCursorPreferences.standard
        preferences.style = .bar; preferences.forceStyle = true; preferences.blinkSpeed = .off
        view.cursorPreferences = preferences
        let bytes = Array("\u{1b}[3 q\u{1b}]12;#12abef\u{7}\u{1b}[?25l".utf8)
        tc_terminal_write(pane.engine, bytes, bytes.count)
        var requested = TCCursor(); XCTAssertTrue(tc_terminal_cursor(pane.engine, &requested))
        XCTAssertEqual(requested.style, 2); XCTAssertTrue(requested.blinking)
        let displayed = view.cursorPreferences.resolve(requested)
        XCTAssertEqual(displayed.style, 0); XCTAssertFalse(displayed.blinking || displayed.visible)
        XCTAssertEqual(displayed.color, requested.color); XCTAssertEqual(displayed.has_color, requested.has_color)
        preferences.forceStyle = false; preferences.blinkSpeed = .normal; view.cursorPreferences = preferences
        XCTAssertEqual(view.cursorPreferences.resolve(requested).style, 2)
        XCTAssertEqual(view.cursorPreferences.interval, 0.5)
    }

    func testCustomFastBlinkIntervalHonorsSub50msUpToRefreshCap() throws {
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        let view = TerminalView(pane: pane)

        var fast = TerminalCursorPreferences.standard
        fast.blinkSpeed = .custom
        fast.blinkIntervalMilliseconds = 20
        view.cursorPreferences = fast
        #if DEBUG
        let twentyMs = try XCTUnwrap(view.debugCursorBlinkTimerInterval)
        XCTAssertEqual(twentyMs, 0.02, accuracy: 0.0001, "20 ms custom blink interval must not be clamped to 50 ms")
        #endif

        fast.blinkIntervalMilliseconds = 1
        view.cursorPreferences = fast
        #if DEBUG
        let oneMs = try XCTUnwrap(view.debugCursorBlinkTimerInterval)
        XCTAssertEqual(oneMs, TerminalView.minimumCursorBlinkInterval, accuracy: 0.0001,
                       "Sub-frame custom blink intervals clamp safely at the 120 Hz hardware cap")
        #endif
    }
}
