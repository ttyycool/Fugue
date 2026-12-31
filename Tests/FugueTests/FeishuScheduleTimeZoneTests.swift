import Combine
import Foundation
import FugueCodingAgents
import FugueConfigurationValue
import FugueControlProtocol
import XCTest
@testable import Fugue
import FugueTestDefaults

final class FeishuScheduleTimeZoneTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        Localization.shared.set(.english)
        suiteName = TestDefaults.name("local.fugue.schedule-p13-tz-tests.\(UUID().uuidString)")
        defaults = TestDefaults.suite(suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-schedule-p13-tz-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        let drained = expectation(description: "PTY fixtures reaped")
        PTYShutdown.shared.whenFinished { drained.fulfill() }
        wait(for: [drained], timeout: 5)
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tempDir)
        Localization.shared.set(.english)
        super.tearDown()
    }

    private func makeDate(
        _ year: Int,
        _ month: Int,
        _ day: Int,
        _ hour: Int,
        _ minute: Int = 0,
        _ second: Int = 0,
        timeZoneID: String = "UTC"
    ) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: timeZoneID)!
        return cal.date(from: DateComponents(
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute,
            second: second
        ))!
    }

    func testTimeZoneIdentifierValidationAcceptsIANAAndRejectsInvalidOrAmbiguous() {
        XCTAssertEqual(FugueScheduleTimeZone.validatedIdentifier("Asia/Singapore"), "Asia/Singapore")
        XCTAssertEqual(FugueScheduleTimeZone.validatedIdentifier("  Asia/Shanghai  "), "Asia/Shanghai")
        XCTAssertEqual(FugueScheduleTimeZone.validatedIdentifier("America/Los_Angeles"), "America/Los_Angeles")
        XCTAssertEqual(FugueScheduleTimeZone.validatedIdentifier("UTC"), "UTC")
        XCTAssertEqual(FugueScheduleTimeZone.validatedIdentifier("GMT"), "GMT")
        XCTAssertEqual(FugueScheduleTimeZone.validatedIdentifier("Etc/UTC"), "Etc/UTC")
        XCTAssertEqual(FugueScheduleTimeZone.validatedIdentifier("Etc/GMT-8"), "Etc/GMT-8")

        for invalid in [
            "",
            "   ",
            "system",
            "Mars/Olympus",
            "Etc/Unknown",
            "GMT+8",
            "UTC+8",
            "PST",
            "../etc/passwd",
            "/Asia/Singapore",
            "Asia/Singapore; rm -rf /",
            "Asia/Singapore\n"
        ] {
            XCTAssertNil(
                FugueScheduleTimeZone.validatedIdentifier(invalid),
                "Expected '\(invalid)' to be rejected as an invalid IANA time zone"
            )
        }
    }

    // MARK: - 2. Preferences & Legacy JSON Backward Compatibility

    func testPreferencesAndLegacyScheduleJSONBackwardCompatibility() throws {
        // Legacy preferences JSON without `scheduleDefaultTimeZone` must decode cleanly as nil.
        let legacyPrefsJSON = """
        {
          "format": "fugue-feishu-bridge-v1",
          "enabled": true,
          "appID": "cli_legacy",
          "targetID": "ou_legacy",
          "scheduleDefaultTarget": "direct",
          "scheduleDefaultTitleTemplate": "⏰ {{name}} {{date}}"
        }
        """
        let decodedLegacy = try JSONDecoder().decode(FeishuBridgePreferences.self, from: Data(legacyPrefsJSON.utf8))
        XCTAssertTrue(decodedLegacy.enabled)
        XCTAssertEqual(decodedLegacy.appID, "cli_legacy")
        XCTAssertNil(decodedLegacy.scheduleDefaultTimeZone)

        // Invalid time zone in stored JSON falls back safely to nil instead of breaking decode.
        let badTZPrefsJSON = """
        {
          "format": "fugue-feishu-bridge-v1",
          "scheduleDefaultTimeZone": "Mars/Olympus"
        }
        """
        let decodedBadTZ = try JSONDecoder().decode(FeishuBridgePreferences.self, from: Data(badTZPrefsJSON.utf8))
        XCTAssertNil(decodedBadTZ.scheduleDefaultTimeZone)

        // Valid `scheduleDefaultTimeZone` persists through UserDefaults save/load.
        var prefs = FeishuBridgePreferences.standard
        prefs.scheduleDefaultTimeZone = "Asia/Singapore"
        prefs.save(defaults, postNotification: false)
        let reloaded = FeishuBridgePreferences.load(defaults)
        XCTAssertEqual(reloaded.scheduleDefaultTimeZone, "Asia/Singapore")

        // Resetting back to nil persists cleanly.
        var cleared = reloaded
        cleared.scheduleDefaultTimeZone = nil
        cleared.save(defaults, postNotification: false)
        XCTAssertNil(FeishuBridgePreferences.load(defaults).scheduleDefaultTimeZone)

        // Legacy `feishu-schedules.json` with a cron task missing `timeZoneID`, plus once and interval tasks.
        let legacySchedulesJSON = """
        [
          {
            "id": "legacy-cron-no-tz",
            "name": "Legacy Cron",
            "trigger": { "cron": { "expression": "0 9 * * *" } },
            "prompt": "morning check"
          },
          {
            "id": "legacy-interval-1",
            "name": "Legacy Interval",
            "trigger": { "interval": { "minutes": 30 } },
            "prompt": "ping"
          },
          {
            "id": "legacy-once-1",
            "name": "Legacy Once",
            "trigger": { "once": { "at": "2026-12-15T01:00:00Z" } },
            "prompt": "remind"
          }
        ]
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decodedTasks = try decoder.decode([FeishuScheduledTask].self, from: Data(legacySchedulesJSON.utf8))
        XCTAssertEqual(decodedTasks.count, 3)

        let la = TimeZone(identifier: "America/Los_Angeles")!
        XCTAssertEqual(
            decodedTasks[0].trigger.runtimeTimeZone(defaultTimeZoneID: "Asia/Singapore", systemTimeZone: la).identifier,
            "Asia/Singapore"
        )
        XCTAssertEqual(
            decodedTasks[0].trigger.runtimeTimeZone(defaultTimeZoneID: nil, systemTimeZone: la).identifier,
            "America/Los_Angeles"
        )
        XCTAssertEqual(
            decodedTasks[1].trigger.runtimeTimeZone(defaultTimeZoneID: "Asia/Singapore", systemTimeZone: la).identifier,
            "Asia/Singapore"
        )
        XCTAssertEqual(
            decodedTasks[2].trigger.runtimeTimeZone(defaultTimeZoneID: nil, systemTimeZone: la).identifier,
            "America/Los_Angeles"
        )
    }

    // MARK: - 3. Unified Runtime Time Zone Helper

    func testUnifiedRuntimeTimeZoneResolutionAcrossAllTriggerTypes() {
        let la = TimeZone(identifier: "America/Los_Angeles")!

        let explicitCron = FeishuScheduledTask(
            id: "t-cron",
            name: "Cron",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Singapore"),
            prompt: "hi"
        )
        let legacyNilCron = FeishuScheduledTask(
            id: "t-legacy-cron",
            name: "Legacy",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: nil),
            prompt: "hi"
        )
        let intervalTask = FeishuScheduledTask(
            id: "t-interval",
            name: "Interval",
            trigger: .interval(minutes: 60),
            prompt: "hi"
        )
        let onceTask = FeishuScheduledTask(
            id: "t-once",
            name: "Once",
            trigger: .once(at: makeDate(2026, 12, 10, 1, 0)),
            prompt: "hi"
        )

        // Explicit cron time zone always wins over default and system time zones.
        XCTAssertEqual(explicitCron.trigger.runtimeTimeZone(defaultTimeZoneID: "America/New_York", systemTimeZone: la).identifier, "Asia/Singapore")
        XCTAssertEqual(explicitCron.trigger.runtimeTimeZone(defaultTimeZoneID: "America/New_York", systemTimeZone: la).identifier, "Asia/Singapore")

        // Interval, once, and legacy nil-tz cron use global default when configured, otherwise system time zone.
        for task in [legacyNilCron, intervalTask, onceTask] {
            XCTAssertEqual(task.trigger.runtimeTimeZone(defaultTimeZoneID: "Asia/Singapore", systemTimeZone: la).identifier, "Asia/Singapore")
            XCTAssertEqual(task.trigger.runtimeTimeZone(defaultTimeZoneID: nil, systemTimeZone: la).identifier, "America/Los_Angeles")
        }
    }
}
