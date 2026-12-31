import Foundation
import FugueControlProtocol
import XCTest
@testable import Fugue
import FugueTestDefaults

final class FeishuWorkCalendarTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        suiteName = TestDefaults.name("local.fugue.work-calendar-tests.\(UUID().uuidString)")
        defaults = TestDefaults.suite(suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-work-calendar-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func shanghaiDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 9, _ minute: Int = 0) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return cal.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    // MARK: - 1. Built-in 2027 CN Calendar Data

    func testBuiltinChina2027StatutoryHolidaysAndMakeupWorkdays() throws {
        let cal = try FeishuWorkCalendarRegistry.resolve(calendarID: "cn", localFileURL: nil, autoFileURL: nil)
        XCTAssertEqual(cal.coverage.start, "2026-01-01")
        XCTAssertEqual(cal.coverage.end, "2027-12-31")

        // Verify exact counts matching botmux cn.json (2026: 33 rest / 6 work; 2027: 29 rest / 5 work).
        XCTAssertEqual(cal.restDates.filter { $0.hasPrefix("2026-") }.count, 33)
        XCTAssertEqual(cal.workDates.filter { $0.hasPrefix("2026-") }.count, 6)
        XCTAssertEqual(cal.restDates.filter { $0.hasPrefix("2027-") }.count, 29)
        XCTAssertEqual(cal.workDates.filter { $0.hasPrefix("2027-") }.count, 5)

        // Spot-check 2027 Spring Festival & statutory rest dates against 国办发明电〔2026〕10号.
        for (month, day) in [(1, 1), (2, 5), (2, 8), (2, 13), (5, 1), (6, 9), (9, 15), (10, 1)] {
            let check = FeishuWorkCalendarRegistry.check(calendar: cal, calendarID: "cn", at: shanghaiDate(2027, month, day))
            XCTAssertEqual(check.status, .rest, "2027-\(month)-\(day) should be a rest day")
            XCTAssertEqual(check.reason, .restDate)
        }

        // Spot-check 2027 makeup workdays (weekends swapped to workdays).
        for (month, day) in [(1, 31), (2, 14), (5, 8), (9, 26), (10, 9)] {
            let check = FeishuWorkCalendarRegistry.check(calendar: cal, calendarID: "cn", at: shanghaiDate(2027, month, day))
            XCTAssertEqual(check.status, .working, "2027-\(month)-\(day) should be a makeup workday")
            XCTAssertEqual(check.reason, .workDate)
        }

        // 2028 is outside built-in coverage.
        let out2028 = FeishuWorkCalendarRegistry.check(calendar: cal, calendarID: "cn", at: shanghaiDate(2028, 1, 5))
        XCTAssertEqual(out2028.status, .error)
        XCTAssertEqual(out2028.reason, .calendarOutOfCoverage)

        // Cron nextEligibleRun skips 2027 Spring Festival (2027-02-05..2027-02-13) and lands on makeup Sunday 2027-02-14.
        let trigger = FeishuScheduleTrigger.cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai")
        let afterFeb4 = trigger.nextEligibleRun(
            after: shanghaiDate(2027, 2, 4, 10, 0),
            calendarID: "cn",
            dayType: .workday,
            localFileURL: nil,
            autoFileURL: nil
        )
        XCTAssertEqual(afterFeb4.nextRunAt, shanghaiDate(2027, 2, 14, 9, 0))
    }

    // MARK: - 2. Auto-Updater Tests

    func testCorruptManagedAutoFileFallsBackToBuiltin() throws {
        let autoURL = tempDir.appendingPathComponent("feishu-work-calendars.auto.json")

        // Malformed JSON.
        try "{not valid json".write(to: autoURL, atomically: true, encoding: .utf8)
        let resolved1 = try FeishuWorkCalendarRegistry.resolveDetailed(calendarID: "cn", localFileURL: nil, autoFileURL: autoURL)
        XCTAssertEqual(resolved1.source, .builtin)
        XCTAssertEqual(resolved1.definition.coverage.end, "2027-12-31")

        // Structurally valid JSON but semantically invalid calendar (same date in restDates & workDates).
        let invalidCalJSON = """
        {
          "version": 1,
          "calendars": {
            "cn": {
              "timeZone": "Asia/Shanghai",
              "coverage": { "start": "2026-01-01", "end": "2028-12-31" },
              "workWeek": [1, 2, 3, 4, 5],
              "restDates": ["2028-01-01"],
              "workDates": ["2028-01-01"]
            }
          }
        }
        """
        try invalidCalJSON.write(to: autoURL, atomically: true, encoding: .utf8)
        let resolved2 = try FeishuWorkCalendarRegistry.resolveDetailed(calendarID: "cn", localFileURL: nil, autoFileURL: autoURL)
        XCTAssertEqual(resolved2.source, .builtin)
        XCTAssertEqual(resolved2.definition.coverage.end, "2027-12-31")
    }

    func testCalendarResolutionPriorityCustomOverAutoOverBuiltin() throws {
        let localURL = tempDir.appendingPathComponent("feishu-work-calendars.json")
        let autoURL = tempDir.appendingPathComponent("feishu-work-calendars.auto.json")

        // 1. Built-in only.
        let rBuiltin = try FeishuWorkCalendarRegistry.resolveDetailed(calendarID: "cn", localFileURL: localURL, autoFileURL: autoURL)
        XCTAssertEqual(rBuiltin.source, .builtin)
        XCTAssertEqual(rBuiltin.definition.coverage.end, "2027-12-31")

        // 2. Managed auto file overrides built-in.
        let autoJSON = """
        {
          "version": 1,
          "calendars": {
            "cn": {
              "displayNames": { "zh": "中国法定工作日历", "en": "China Statutory Work Calendar" },
              "timeZone": "Asia/Shanghai",
              "coverage": { "start": "2026-01-01", "end": "2028-12-31" },
              "workWeek": [1, 2, 3, 4, 5],
              "restDates": ["2028-01-01"],
              "workDates": ["2028-01-02"]
            }
          }
        }
        """
        try autoJSON.write(to: autoURL, atomically: true, encoding: .utf8)
        let rAuto = try FeishuWorkCalendarRegistry.resolveDetailed(calendarID: "cn", localFileURL: localURL, autoFileURL: autoURL)
        XCTAssertEqual(rAuto.source, .autoUpdated)
        XCTAssertEqual(rAuto.definition.coverage.end, "2028-12-31")
        XCTAssertEqual(
            FeishuWorkCalendarRegistry.check(calendar: rAuto.definition, calendarID: "cn", at: shanghaiDate(2028, 1, 2)).status,
            .working
        )

        // 3. User custom file overrides both auto and built-in.
        let customJSON = """
        {
          "version": 1,
          "calendars": {
            "cn": {
              "displayNames": { "zh": "自定义中国日历", "en": "Custom CN Calendar" },
              "timeZone": "Asia/Shanghai",
              "coverage": { "start": "2026-01-01", "end": "2028-12-31" },
              "workWeek": [1, 2, 3, 4, 5],
              "restDates": ["2028-01-01", "2028-01-02"],
              "workDates": []
            }
          }
        }
        """
        try customJSON.write(to: localURL, atomically: true, encoding: .utf8)
        let rCustom = try FeishuWorkCalendarRegistry.resolveDetailed(calendarID: "cn", localFileURL: localURL, autoFileURL: autoURL)
        XCTAssertEqual(rCustom.source, .local)
        XCTAssertEqual(rCustom.definition.displayNames?.en, "Custom CN Calendar")
        XCTAssertEqual(
            FeishuWorkCalendarRegistry.check(calendar: rCustom.definition, calendarID: "cn", at: shanghaiDate(2028, 1, 2)).status,
            .rest
        )
    }

    // MARK: - 6. Backward Compatibility for Legacy JSON Files

    @MainActor
    func testLegacySchedulesRunsAndPreferencesDecodeCleanly() throws {
        // P3a-era feishu-schedules.json (has stats without calendarOutOfCoverageAlertSentAt).
        let legacySchedulesJSON = """
        [
          {
            "agent": "claude",
            "calendarDayType": "workday",
            "calendarID": "cn",
            "createdAt": "2026-11-01T01:00:00Z",
            "deliveryMode": "notifyOnly",
            "id": "legacy-p3a-task",
            "name": "P3a Task",
            "prompt": "Ping",
            "silent": false,
            "state": "active",
            "stats": {
              "completed": 4,
              "consecutiveFailures": 1,
              "dispatched": 4,
              "failed": 1,
              "missed": 0,
              "skipped": 2
            },
            "target": "direct",
            "trigger": { "cron": { "expression": "0 9 * * *", "timeZoneID": "Asia/Shanghai" } },
            "updatedAt": "2026-11-01T01:00:00Z",
            "workingDirectory": "~"
          }
        ]
        """
        let legacyRunsJSON = """
        [
          {
            "detail": "ok",
            "finishedAt": "2026-11-01T01:01:00Z",
            "id": "legacy-run-1",
            "outcome": "completed",
            "startedAt": "2026-11-01T01:00:00Z",
            "taskID": "legacy-p3a-task",
            "taskName": "P3a Task",
            "triggerKind": "scheduled"
          }
        ]
        """
        try legacySchedulesJSON.write(
            to: tempDir.appendingPathComponent("feishu-schedules.json"),
            atomically: true,
            encoding: .utf8
        )
        try legacyRunsJSON.write(
            to: tempDir.appendingPathComponent("feishu-schedule-runs.json"),
            atomically: true,
            encoding: .utf8
        )

        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        XCTAssertEqual(store.tasks.count, 1)
        XCTAssertEqual(store.tasks[0].stats.completed, 4)
        XCTAssertEqual(store.tasks[0].stats.consecutiveFailures, 1)
        XCTAssertNil(store.tasks[0].stats.calendarOutOfCoverageAlertSentAt)
        XCTAssertEqual(store.runs.count, 1)
        XCTAssertEqual(store.runs[0].outcome, .completed)
        XCTAssertEqual(store.calendarState, .empty)

        // Legacy FeishuBridgePreferences without `scheduleCalendarAutoUpdate` defaults to true.
        let encodedPrefs = try JSONEncoder().encode(FeishuBridgePreferences.standard)
        var legacyPrefsDict = try XCTUnwrap(try JSONSerialization.jsonObject(with: encodedPrefs) as? [String: Any])
        legacyPrefsDict.removeValue(forKey: "scheduleCalendarAutoUpdate")
        let legacyPrefsData = try JSONSerialization.data(withJSONObject: legacyPrefsDict)
        let decodedPrefs = try JSONDecoder().decode(FeishuBridgePreferences.self, from: legacyPrefsData)
        XCTAssertTrue(decodedPrefs.scheduleCalendarAutoUpdate)
    }
}
