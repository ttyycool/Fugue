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

    private final class LockedBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: T

        init(_ value: T) {
            self.storage = value
        }

        func withLock<R>(_ body: (inout T) -> R) -> R {
            lock.lock()
            defer { lock.unlock() }
            return body(&storage)
        }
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

    @MainActor
    func testUpdaterNormalMergeFallbackURLAndUserFileUntouched() async throws {
        let localURL = tempDir.appendingPathComponent("feishu-work-calendars.json")
        let autoURL = tempDir.appendingPathComponent("feishu-work-calendars.auto.json")
        let requestedURLs = LockedBox<[String]>([])

        let json2028 = """
        {
          "year": 2028,
          "papers": ["https://www.gov.cn/zhengce/content/202711/content_2028.htm"],
          "days": [
            { "name": "元旦", "date": "2028-01-01", "isOffDay": true },
            { "name": "元旦", "date": "2028-01-02", "isOffDay": true },
            { "name": "元旦", "date": "2028-01-03", "isOffDay": true },
            { "name": "春节", "date": "2028-01-22", "isOffDay": false }
          ]
        }
        """

        let updater = FeishuWorkCalendarUpdater(
            localFileURLProvider: { localURL },
            autoFileURLProvider: { autoURL },
            now: { self.shanghaiDate(2027, 11, 15, 10, 0) },
            isEnabledProvider: { true },
            fetcher: { url in
                requestedURLs.withLock { $0.append(url.absoluteString) }
                if url.host == "cdn.jsdelivr.net" {
                    return FeishuWorkCalendarFetchResponse(statusCode: 503, data: Data())
                }
                return FeishuWorkCalendarFetchResponse(statusCode: 200, data: Data(json2028.utf8))
            }
        )

        let status = await updater.checkForUpdates()
        XCTAssertEqual(status.outcome, .updated)
        XCTAssertEqual(status.updatedYears, [2028])
        XCTAssertEqual(status.currentCoverageEnd, "2028-12-31")
        XCTAssertEqual(requestedURLs.withLock { $0.count }, 2)
        XCTAssertTrue(requestedURLs.withLock { $0[0] }.contains("cdn.jsdelivr.net"))
        XCTAssertTrue(requestedURLs.withLock { $0[1] }.contains("raw.githubusercontent.com"))

        // User custom file must not be created or modified.
        XCTAssertFalse(FileManager.default.fileExists(atPath: localURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: autoURL.path))

        // Verify managed file contents & provenance metadata.
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let autoFile = try decoder.decode(FeishuWorkCalendarAutoFile.self, from: Data(contentsOf: autoURL))
        XCTAssertEqual(autoFile.version, 1)
        let managedCN = try XCTUnwrap(autoFile.calendars["cn"])
        XCTAssertEqual(managedCN.coverage.start, "2026-01-01")
        XCTAssertEqual(managedCN.coverage.end, "2028-12-31")
        XCTAssertTrue(managedCN.restDates.contains("2028-01-01"))
        XCTAssertTrue(managedCN.workDates.contains("2028-01-22"))
        // Existing 2026 and 2027 dates preserved.
        XCTAssertTrue(managedCN.restDates.contains("2026-02-17"))
        XCTAssertTrue(managedCN.restDates.contains("2027-02-08"))

        let source2028 = try XCTUnwrap(autoFile.sources["cn"]?.first(where: { $0.year == 2028 }))
        XCTAssertTrue(source2028.url.contains("raw.githubusercontent.com"))
        XCTAssertEqual(source2028.papers, ["https://www.gov.cn/zhengce/content/202711/content_2028.htm"])

        // Registry resolves updated 2028 calendar as `.autoUpdated`.
        let resolution = try FeishuWorkCalendarRegistry.resolveDetailed(
            calendarID: "cn",
            localFileURL: localURL,
            autoFileURL: autoURL
        )
        XCTAssertEqual(resolution.source, .autoUpdated)
        XCTAssertEqual(resolution.definition.coverage.end, "2028-12-31")
        let checkRest = FeishuWorkCalendarRegistry.check(calendar: resolution.definition, calendarID: "cn", at: shanghaiDate(2028, 1, 1))
        XCTAssertEqual(checkRest.status, .rest)
        let checkMakeup = FeishuWorkCalendarRegistry.check(calendar: resolution.definition, calendarID: "cn", at: shanghaiDate(2028, 1, 22))
        XCTAssertEqual(checkMakeup.status, .working)
        XCTAssertEqual(checkMakeup.reason, .workDate)

        // Second check in 2027 already covers 2027+1=2028, so zero additional network calls occur.
        let beforeSecondCount = requestedURLs.withLock { $0.count }
        let secondStatus = await updater.checkForUpdates(at: shanghaiDate(2027, 11, 16, 10, 0))
        XCTAssertEqual(secondStatus.outcome, .upToDate)
        XCTAssertEqual(requestedURLs.withLock { $0.count }, beforeSecondCount)
    }

    @MainActor
    func testUpdater404AndEmptyDaysAreNotErrors() async {
        let autoURL = tempDir.appendingPathComponent("feishu-work-calendars.auto.json")

        // Case 1: HTTP 404 on both primary and fallback.
        let updater404 = FeishuWorkCalendarUpdater(
            localFileURLProvider: { nil },
            autoFileURLProvider: { autoURL },
            now: { self.shanghaiDate(2027, 10, 1, 10, 0) },
            isEnabledProvider: { true },
            fetcher: { _ in
                FeishuWorkCalendarFetchResponse(statusCode: 404, data: Data())
            }
        )
        let status404 = await updater404.checkForUpdates()
        XCTAssertEqual(status404.outcome, .notPublished)
        XCTAssertFalse(status404.outcome.isError)
        XCTAssertEqual(status404.pendingYears, [2028])
        XCTAssertFalse(FileManager.default.fileExists(atPath: autoURL.path))

        // Case 2: HTTP 200 with empty `days`.
        let emptyDaysJSON = #"{"year": 2028, "papers": [], "days": []}"#
        let updaterEmpty = FeishuWorkCalendarUpdater(
            localFileURLProvider: { nil },
            autoFileURLProvider: { autoURL },
            now: { self.shanghaiDate(2027, 10, 1, 10, 0) },
            isEnabledProvider: { true },
            fetcher: { _ in
                FeishuWorkCalendarFetchResponse(statusCode: 200, data: Data(emptyDaysJSON.utf8))
            }
        )
        let statusEmpty = await updaterEmpty.checkForUpdates()
        XCTAssertEqual(statusEmpty.outcome, .notPublished)
        XCTAssertFalse(statusEmpty.outcome.isError)
        XCTAssertEqual(statusEmpty.pendingYears, [2028])
        XCTAssertFalse(FileManager.default.fileExists(atPath: autoURL.path))
    }

    @MainActor
    func testUpdaterValidationFailuresDiscardDataAndRecordReason() async {
        let badPayloads: [(name: String, json: String)] = [
            ("year mismatch", #"{"year": 2027, "days": [{"date": "2028-01-01", "isOffDay": true}]}"#),
            ("invalid calendar date", #"{"year": 2028, "days": [{"date": "2028-02-30", "isOffDay": true}]}"#),
            ("date outside requested year", #"{"year": 2028, "days": [{"date": "2029-01-01", "isOffDay": true}]}"#),
            ("duplicate date", #"{"year": 2028, "days": [{"date": "2028-01-01", "isOffDay": true}, {"date": "2028-01-01", "isOffDay": true}]}"#),
            ("conflicting rest and work", #"{"year": 2028, "days": [{"date": "2028-01-01", "isOffDay": true}, {"date": "2028-01-01", "isOffDay": false}]}"#),
        ]

        for bad in badPayloads {
            let autoURL = tempDir.appendingPathComponent("auto-\(UUID().uuidString).json")
            let updater = FeishuWorkCalendarUpdater(
                localFileURLProvider: { nil },
                autoFileURLProvider: { autoURL },
                now: { self.shanghaiDate(2027, 11, 15, 10, 0) },
                isEnabledProvider: { true },
                fetcher: { _ in
                    FeishuWorkCalendarFetchResponse(statusCode: 200, data: Data(bad.json.utf8))
                }
            )
            let status = await updater.checkForUpdates()
            XCTAssertEqual(status.outcome, .validationFailed, "Expected validationFailed for \(bad.name)")
            XCTAssertTrue(status.outcome.isError, "Expected error for \(bad.name)")
            XCTAssertFalse(status.detail.isEmpty, "Expected recorded reason for \(bad.name)")
            XCTAssertEqual(status.currentCoverageEnd, "2027-12-31", "Coverage must stay unchanged for \(bad.name)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: autoURL.path), "Invalid data must not be written for \(bad.name)")
        }
    }

    func testCorruptManagedAutoFileFallsBackToBuiltin() throws {
        let autoURL = tempDir.appendingPathComponent("feishu-work-calendars.auto.json")

        // Malformed JSON.
        try "{not valid json".write(to: autoURL, atomically: true, encoding: .utf8)
        let resolved1 = try FeishuWorkCalendarRegistry.resolveDetailed(calendarID: "cn", localFileURL: nil, autoFileURL: autoURL)
        XCTAssertEqual(resolved1.source, .builtin)
        XCTAssertEqual(resolved1.definition.coverage.end, "2027-12-31")

        let list1 = FeishuWorkCalendarRegistry.listCalendars(localFileURL: nil, autoFileURL: autoURL)
        XCTAssertEqual(list1.first(where: { $0.id == "cn" })?.kind, .builtin)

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

    @MainActor
    func testUpdaterDisabledDoesNotPerformNetworkRequests() async {
        let autoURL = tempDir.appendingPathComponent("feishu-work-calendars.auto.json")
        let fetchCount = LockedBox<Int>(0)
        let updater = FeishuWorkCalendarUpdater(
            localFileURLProvider: { nil },
            autoFileURLProvider: { autoURL },
            now: { self.shanghaiDate(2027, 11, 15, 10, 0) },
            isEnabledProvider: { false },
            fetcher: { _ in
                fetchCount.withLock { $0 += 1 }
                XCTFail("Network fetcher must not be invoked when scheduleCalendarAutoUpdate is disabled")
                return FeishuWorkCalendarFetchResponse(statusCode: 500, data: Data())
            }
        )

        let status = await updater.checkForUpdates()
        XCTAssertEqual(fetchCount.withLock { $0 }, 0)
        XCTAssertEqual(status.outcome, .disabled)
        XCTAssertFalse(status.enabled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: autoURL.path))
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
        let listed = FeishuWorkCalendarRegistry.listCalendars(localFileURL: localURL, autoFileURL: autoURL)
        XCTAssertEqual(listed.filter { $0.id == "cn" }.count, 1)
        XCTAssertEqual(listed.first(where: { $0.id == "cn" })?.kind, .local)
    }

    // MARK: - 3. Expiry Reminder Throttling & Persistence

    @MainActor
    func testExpiryReminderFrequencyAndPersistenceAcrossRestart() async throws {
        var currentTime = shanghaiDate(2027, 11, 30, 9, 0) // 31 days before 2027-12-31
        var receivedAlerts: [FeishuScheduleCalendarAlertContext] = []

        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        let engine = FeishuScheduleEngine(store: store) { _, _, _ in
            FeishuScheduleEngine.DispatchResult(outcome: .completed, detail: "ok")
        }
        engine.calendarFileURL = nil
        engine.autoCalendarFileURL = nil
        engine.now = { currentTime }
        engine.calendarAlertSender = { context in
            receivedAlerts.append(context)
            return true
        }

        let task = try engine.addTask(
            name: "Weekday Report",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            calendarID: "cn",
            calendarDayType: .workday,
            prompt: "Send weekday report",
            deliveryMode: .notifyOnly
        )

        // 31 days before expiry -> no reminder.
        await engine.evaluateCalendarExpiryReminders()
        XCTAssertEqual(receivedAlerts.count, 0)

        // 30 days before expiry (2027-12-01) -> first reminder!
        currentTime = shanghaiDate(2027, 12, 1, 9, 0)
        await engine.evaluateCalendarExpiryReminders()
        XCTAssertEqual(receivedAlerts.count, 1)
        XCTAssertEqual(receivedAlerts[0].kind, .expiringSoon)
        XCTAssertEqual(receivedAlerts[0].calendarID, "cn")
        XCTAssertEqual(receivedAlerts[0].coverageEnd, "2027-12-31")
        XCTAssertEqual(receivedAlerts[0].daysRemaining, 30)
        XCTAssertEqual(receivedAlerts[0].affectedTasks.map(\.id), [task.id])

        // 5 days later (25 days remaining, > 7 days -> weekly cooldown) -> suppressed.
        currentTime = shanghaiDate(2027, 12, 6, 9, 0)
        await engine.evaluateCalendarExpiryReminders()
        XCTAssertEqual(receivedAlerts.count, 1)

        // 7 days later (2027-12-08, 23 days remaining) -> second reminder allowed!
        currentTime = shanghaiDate(2027, 12, 8, 9, 0)
        await engine.evaluateCalendarExpiryReminders()
        XCTAssertEqual(receivedAlerts.count, 2)
        XCTAssertEqual(receivedAlerts[1].daysRemaining, 23)

        // Simulate restart: reload store from tempDir; 3 days later (2027-12-11) must stay suppressed!
        let reloadedStore = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        let restartedEngine = FeishuScheduleEngine(store: reloadedStore) { _, _, _ in
            FeishuScheduleEngine.DispatchResult(outcome: .completed, detail: "ok")
        }
        restartedEngine.calendarFileURL = nil
        restartedEngine.autoCalendarFileURL = nil
        restartedEngine.now = { currentTime }
        restartedEngine.calendarAlertSender = { context in
            receivedAlerts.append(context)
            return true
        }
        currentTime = shanghaiDate(2027, 12, 11, 9, 0)
        await restartedEngine.evaluateCalendarExpiryReminders()
        XCTAssertEqual(receivedAlerts.count, 2, "Persisted reminder timestamp must survive restart")

        // 7 days remaining (2027-12-24, <= 7 days -> daily cooldown) -> third reminder!
        currentTime = shanghaiDate(2027, 12, 24, 9, 0)
        await restartedEngine.evaluateCalendarExpiryReminders()
        XCTAssertEqual(receivedAlerts.count, 3)
        XCTAssertEqual(receivedAlerts[2].daysRemaining, 7)

        // 12 hours later same day -> suppressed (< 24h).
        currentTime = shanghaiDate(2027, 12, 24, 21, 0)
        await restartedEngine.evaluateCalendarExpiryReminders()
        XCTAssertEqual(receivedAlerts.count, 3)

        // Next day (24h elapsed, 6 days remaining) -> fourth reminder!
        currentTime = shanghaiDate(2027, 12, 25, 9, 0)
        await restartedEngine.evaluateCalendarExpiryReminders()
        XCTAssertEqual(receivedAlerts.count, 4)
        XCTAssertEqual(receivedAlerts[3].daysRemaining, 6)

        // Pause the only task using `cn` -> next day must NOT remind!
        _ = restartedEngine.setPaused(true, idOrName: task.id)
        currentTime = shanghaiDate(2027, 12, 26, 9, 0)
        await restartedEngine.evaluateCalendarExpiryReminders()
        XCTAssertEqual(receivedAlerts.count, 4, "Paused tasks should not trigger expiry reminders")

        // Resume task, but provide 2028 data via auto file -> no reminder!
        _ = restartedEngine.setPaused(false, idOrName: task.id)
        let autoURL = tempDir.appendingPathComponent("feishu-work-calendars.auto.json")
        let extended2028 = try FeishuWorkCalendarUpdater.merge(
            year: 2028,
            restDates: ["2028-01-01"],
            workDates: [],
            into: FeishuWorkCalendarRegistry.builtinChina
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let fileData = try encoder.encode(FeishuWorkCalendarAutoFile(
            version: 1,
            updatedAt: currentTime,
            calendars: ["cn": extended2028]
        ))
        try fileData.write(to: autoURL, options: [.atomic])
        restartedEngine.autoCalendarFileURL = autoURL

        currentTime = shanghaiDate(2027, 12, 27, 9, 0)
        await restartedEngine.evaluateCalendarExpiryReminders()
        XCTAssertEqual(receivedAlerts.count, 4, "Once next year data exists, no expiry reminder should be sent")
    }

    // MARK: - 4. Out-of-Coverage Behavior, First Immediate Alert, Recovery & ls/show Display

    @MainActor
    func testOutOfCoverageKeepsNextRunNonNilFailsVisiblyAlertsOnceImmediatelyAndAutoRecovers() async throws {
        var currentTime = shanghaiDate(2027, 12, 31, 10, 0)
        var dispatchCount = 0
        var calendarAlerts: [FeishuScheduleCalendarAlertContext] = []
        var failureAlerts: [FeishuScheduleFailureAlertContext] = []
        let autoURL = tempDir.appendingPathComponent("feishu-work-calendars.auto.json")

        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        let engine = FeishuScheduleEngine(store: store) { _, _, _ in
            dispatchCount += 1
            return FeishuScheduleEngine.DispatchResult(outcome: .completed, messageID: "om_ok", detail: "sent")
        }
        engine.calendarFileURL = nil
        engine.autoCalendarFileURL = autoURL // does not exist yet -> built-in ends 2027-12-31
        engine.now = { currentTime }
        engine.failureAlertThresholdProvider = { 3 }
        engine.calendarAlertSender = { context in
            calendarAlerts.append(context)
            return true
        }
        engine.failureAlertSender = { context in
            failureAlerts.append(context)
            return true
        }

        // Adding task on 2027-12-31 10:00: next trigger (2028-01-01 09:00) is out of coverage,
        // yet nextRunAt MUST NOT be nil!
        let task = try engine.addTask(
            name: "Daily Digest",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            calendarID: "cn",
            calendarDayType: .workday,
            prompt: "Generate digest",
            deliveryMode: .notifyOnly
        )
        XCTAssertEqual(task.nextRunAt, shanghaiDate(2028, 1, 1, 9, 0))
        let preview = engine.preview(for: task)
        XCTAssertEqual(preview.nextRunAt, shanghaiDate(2028, 1, 1, 9, 0))
        XCTAssertEqual(preview.calendarCheck?.reason, .calendarOutOfCoverage)
        XCTAssertEqual(engine.calendarStatus(for: task)?.isExpired, true)

        // 1st out-of-coverage firing (2028-01-01 09:00): fails, advances nextRunAt, sends immediate owner DM ONCE.
        currentTime = shanghaiDate(2028, 1, 1, 9, 0)
        await engine.tick()
        XCTAssertEqual(dispatchCount, 0)
        var t = try XCTUnwrap(engine.findTask(matching: task.id))
        XCTAssertEqual(t.nextRunAt, shanghaiDate(2028, 1, 2, 9, 0))
        XCTAssertEqual(t.stats.failed, 1)
        XCTAssertEqual(t.stats.consecutiveFailures, 1)
        XCTAssertNotNil(t.stats.calendarOutOfCoverageAlertSentAt)
        XCTAssertEqual(engine.runs.first?.outcome, .failed)
        XCTAssertEqual(engine.runs.first?.calendarCheck?.reason, .calendarOutOfCoverage)
        XCTAssertEqual(calendarAlerts.count, 1)
        XCTAssertEqual(calendarAlerts[0].kind, .outOfCoverage)
        XCTAssertEqual(calendarAlerts[0].outOfCoverageDate, "2028-01-01")
        XCTAssertEqual(failureAlerts.count, 0)

        // 2nd out-of-coverage firing (2028-01-02 09:00): fails, advances nextRunAt, MUST NOT re-send immediate alert.
        currentTime = shanghaiDate(2028, 1, 2, 9, 0)
        await engine.tick()
        t = try XCTUnwrap(engine.findTask(matching: task.id))
        XCTAssertEqual(t.nextRunAt, shanghaiDate(2028, 1, 3, 9, 0))
        XCTAssertEqual(t.stats.failed, 2)
        XCTAssertEqual(t.stats.consecutiveFailures, 2)
        XCTAssertEqual(calendarAlerts.count, 1, "First out-of-coverage alert must only fire once")
        XCTAssertEqual(failureAlerts.count, 0)

        // 3rd out-of-coverage firing (2028-01-03 09:00): reaches consecutive failure threshold -> failure alert fires!
        currentTime = shanghaiDate(2028, 1, 3, 9, 0)
        await engine.tick()
        t = try XCTUnwrap(engine.findTask(matching: task.id))
        XCTAssertEqual(t.nextRunAt, shanghaiDate(2028, 1, 4, 9, 0))
        XCTAssertEqual(t.stats.failed, 3)
        XCTAssertEqual(t.stats.consecutiveFailures, 3)
        XCTAssertEqual(calendarAlerts.count, 1)
        XCTAssertEqual(failureAlerts.count, 1)

        // Supply 2028 calendar data (2028-01-04 is Tuesday, ordinary workday) -> task auto-recovers!
        let extended2028 = try FeishuWorkCalendarUpdater.merge(
            year: 2028,
            restDates: ["2028-01-01", "2028-01-02", "2028-01-03"],
            workDates: [],
            into: FeishuWorkCalendarRegistry.builtinChina
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(FeishuWorkCalendarAutoFile(
            version: 1,
            updatedAt: currentTime,
            calendars: ["cn": extended2028]
        ))
        try data.write(to: autoURL, options: [.atomic])

        currentTime = shanghaiDate(2028, 1, 4, 9, 0)
        await engine.tick()
        XCTAssertEqual(dispatchCount, 1)
        t = try XCTUnwrap(engine.findTask(matching: task.id))
        XCTAssertEqual(t.lastRunOutcome, .completed)
        XCTAssertEqual(t.stats.completed, 1)
        XCTAssertEqual(t.stats.consecutiveFailures, 0)
        XCTAssertNil(t.stats.failureAlertSentAt)
        XCTAssertNil(t.stats.calendarOutOfCoverageAlertSentAt)
        XCTAssertEqual(t.nextRunAt, shanghaiDate(2028, 1, 5, 9, 0))
        XCTAssertEqual(engine.calendarStatus(for: t)?.isExpired, false)
    }

    @MainActor
    func testCoordinatorSendsCalendarAlertsToOwnerDMAndLsShowExposeExpiredState() async throws {
        let mock = MockFeishuMessaging()
        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: mock, modelsProvider: { [] })
        defer { coordinator.stop() }
        coordinator.scheduleEngine.calendarFileURL = nil
        coordinator.scheduleEngine.autoCalendarFileURL = nil
        let expiredNow = shanghaiDate(2028, 1, 5, 8, 0)
        coordinator.scheduleEngine.now = { expiredNow }

        // Configure group default target so calendar alerts route to scheduleDefaultTarget with @ owner mention.
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_cal_alert",
            appSecret: "sec_cal_alert",
            targetID: "oc_default_group",
            receiveIDType: .chatID,
            allowInboundControl: true,
            ownerOpenID: "ou_owner_dm",
            scheduleDefaultTarget: .group(chatID: "oc_default_group")
        ))

        let task = try coordinator.addScheduledTask(
            name: "Morning Sync",
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            calendarID: "cn",
            calendarDayType: .workday,
            prompt: "Run sync",
            deliveryMode: .notifyOnly
        )

        // Verify `schedule.list` and `schedule.show` flag calendar expiration cleanly.
        let listResp = try await LocalControlRouter.dispatchFeishuControl(
            subcommand: "schedule.list",
            args: [:],
            bridge: coordinator
        )()
        let listTasks = try XCTUnwrap(listResp["tasks"] as? [[String: Any]])
        XCTAssertEqual(listTasks.first?["calendar_expired"] as? Bool, true)
        XCTAssertEqual(listTasks.first?["calendar_coverage_end"] as? String, "2027-12-31")
        let lsText = ControlCLIFormatter.formatFeishu(listResp, subcommand: "schedule.list")
        XCTAssertTrue(lsText.contains("[calendar expired]"), "Expected expired marker in ls output: \(lsText)")

        let showResp = try await LocalControlRouter.dispatchFeishuControl(
            subcommand: "schedule.show",
            args: ["id": task.id],
            bridge: coordinator
        )()
        XCTAssertEqual(showResp["calendar_expired"] as? Bool, true)
        XCTAssertEqual(showResp["calendar_coverage_end"] as? String, "2027-12-31")
        let showText = ControlCLIFormatter.formatFeishu(showResp, subcommand: "schedule.show")
        XCTAssertTrue(showText.contains("[calendar expired: ended 2027-12-31]"), "Expected expired marker in show output: \(showText)")

        // Send expiringSoon and outOfCoverage cards via coordinator and confirm scheduleDefaultTarget delivery with @ owner.
        let expiringSent = await coordinator.sendScheduledCalendarAlertCard(FeishuScheduleCalendarAlertContext(
            kind: .expiringSoon,
            calendarID: "cn",
            calendarDisplayName: "China Statutory Work Calendar",
            coverageEnd: "2027-12-31",
            daysRemaining: 10,
            affectedTasks: [task],
            outOfCoverageDate: nil,
            autoUpdateEnabled: true
        ))
        XCTAssertTrue(expiringSent)

        let outOfCovSent = await coordinator.sendScheduledCalendarAlertCard(FeishuScheduleCalendarAlertContext(
            kind: .outOfCoverage,
            calendarID: "cn",
            calendarDisplayName: "China Statutory Work Calendar",
            coverageEnd: "2027-12-31",
            daysRemaining: nil,
            affectedTasks: [task],
            outOfCoverageDate: "2028-01-05",
            autoUpdateEnabled: true
        ))
        XCTAssertTrue(outOfCovSent)

        XCTAssertEqual(mock.postedCards.count, 2)
        for posted in mock.postedCards {
            XCTAssertEqual(posted.receiveID, "oc_default_group")
            XCTAssertEqual(posted.receiveType, "chat_id")
            let cardText = String(decoding: posted.data, as: UTF8.self)
            XCTAssertTrue(cardText.contains("Morning Sync"))
            XCTAssertTrue(cardText.contains("2027-12-31"))
            XCTAssertTrue(cardText.contains("feishu-work-calendars.json"))
            XCTAssertTrue(cardText.contains("<at id=ou_owner_dm></at>"), cardText)
        }
    }

    // MARK: - 5. CLI `calendars --refresh` Parsing, Dispatch & Formatting

    @MainActor
    func testCLICalendarsRefreshParsingDispatchAndFormatting() async throws {
        let refreshInv = try ControlCLIParser.parse(
            ["feishu", "schedule", "calendars", "--refresh", "--date", "2028-01-01", "--json"],
            environment: [:]
        )
        XCTAssertEqual(refreshInv.request.op, "feishu")
        XCTAssertEqual(refreshInv.request.action, "schedule.calendars")
        XCTAssertEqual(refreshInv.request.args?["refresh"], .bool(true))
        XCTAssertEqual(refreshInv.request.args?["date"], .string("2028-01-01"))
        XCTAssertTrue(refreshInv.json)

        // `--refresh` is rejected on other schedule subcommands and rejects inline values.
        XCTAssertThrowsError(try ControlCLIParser.parse(["feishu", "schedule", "ls", "--refresh"], environment: [:]))
        XCTAssertThrowsError(try ControlCLIParser.parse(["feishu", "schedule", "calendars", "--refresh=true"], environment: [:]))

        // Dispatch `schedule.calendars` with refresh=true through LocalControl.
        let autoURL = tempDir.appendingPathComponent("feishu-work-calendars.auto.json")
        let mock = MockFeishuMessaging()
        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: mock, modelsProvider: { [] })
        defer { coordinator.stop() }
        coordinator.scheduleEngine.calendarFileURL = nil
        coordinator.scheduleEngine.autoCalendarFileURL = autoURL
        coordinator.scheduleEngine.now = { self.shanghaiDate(2027, 11, 20, 12, 0) }
        coordinator.scheduleEngine.calendarUpdater.fetcher = { _ in
            let body = #"{"year": 2028, "papers": ["https://www.gov.cn/2028"], "days": [{"name": "元旦", "date": "2028-01-01", "isOffDay": true}]}"#
            return FeishuWorkCalendarFetchResponse(statusCode: 200, data: Data(body.utf8))
        }

        let resp = try await LocalControlRouter.dispatchFeishuControl(
            subcommand: "schedule.calendars",
            args: ["refresh": true, "date": "2028-01-01"],
            bridge: coordinator
        )()
        XCTAssertEqual(resp["refreshed"] as? Bool, true)
        let calendars = try XCTUnwrap(resp["calendars"] as? [[String: Any]])
        let cn = try XCTUnwrap(calendars.first(where: { ($0["id"] as? String) == "cn" }))
        XCTAssertEqual(cn["source"] as? String, "auto_updated")
        XCTAssertEqual(cn["coverage_start"] as? String, "2026-01-01")
        XCTAssertEqual(cn["coverage_end"] as? String, "2028-12-31")
        XCTAssertEqual(cn["status"] as? String, "rest")

        let autoUpdate = try XCTUnwrap(resp["auto_update"] as? [String: Any])
        XCTAssertEqual(autoUpdate["enabled"] as? Bool, true)
        XCTAssertEqual(autoUpdate["outcome"] as? String, "updated")
        XCTAssertEqual(autoUpdate["coverage_end"] as? String, "2028-12-31")

        let formatted = ControlCLIFormatter.formatFeishu(resp, subcommand: "schedule.calendars")
        XCTAssertTrue(formatted.contains("cn"))
        XCTAssertTrue(formatted.contains("[auto-updated]"))
        XCTAssertTrue(formatted.contains("coverage:2026-01-01..2028-12-31"))
        XCTAssertTrue(formatted.contains("Auto-update: enabled"))
        XCTAssertTrue(formatted.contains("result=updated"))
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

    @MainActor
    func testEngineChecksAutoUpdateOnStartAndEvery24Hours() async throws {
        var currentTime = shanghaiDate(2027, 10, 1, 9, 0)
        let autoURL = tempDir.appendingPathComponent("feishu-work-calendars.auto.json")
        let fetchCount = LockedBox<Int>(0)

        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        let engine = FeishuScheduleEngine(store: store) { _, _, _ in
            FeishuScheduleEngine.DispatchResult(outcome: .completed, detail: "ok")
        }
        defer { engine.stop() }
        engine.calendarFileURL = nil
        engine.autoCalendarFileURL = autoURL
        engine.tickInterval = 3600
        engine.now = { currentTime }
        engine.calendarAutoUpdateEnabledProvider = { true }
        engine.calendarUpdater.fetcher = { _ in
            fetchCount.withLock { $0 += 1 }
            return FeishuWorkCalendarFetchResponse(statusCode: 404, data: Data())
        }

        // Start triggers one check immediately (primary + fallback = 2 URL fetches for 2028).
        engine.start()
        for _ in 0..<40 where fetchCount.withLock({ $0 }) == 0 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let afterStartCount = fetchCount.withLock { $0 }
        XCTAssertGreaterThanOrEqual(afterStartCount, 1)

        // Tick 12 hours later -> within 24h window, no new fetch.
        currentTime = currentTime.addingTimeInterval(12 * 3600)
        await engine.tick()
        XCTAssertEqual(fetchCount.withLock { $0 }, afterStartCount)

        // Tick 24 hours after start -> triggers next periodic check!
        currentTime = currentTime.addingTimeInterval(12 * 3600)
        await engine.tick()
        XCTAssertGreaterThan(fetchCount.withLock { $0 }, afterStartCount)
    }
}
