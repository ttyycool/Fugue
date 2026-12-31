import Foundation
import XCTest
@testable import Fugue
import FugueTestDefaults

/// The scheduled tasks, runs and tabs earlier versions of the app kept in its own files: read once
/// more to be handed to the server.
final class FeishuScheduleStoredFormatsTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        suiteName = TestDefaults.name("local.fugue.schedule-stored-formats-tests.\(UUID().uuidString)")
        defaults = TestDefaults.suite(suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-schedule-stored-formats-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func utcDate(
        _ year: Int,
        _ month: Int,
        _ day: Int,
        _ hour: Int = 9,
        _ minute: Int = 0,
        _ second: Int = 0
    ) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        return cal.date(from: DateComponents(
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute,
            second: second
        ))!
    }

    @MainActor
    func testLegacyRunsJSONAndUnknownFutureOutcomeDecodeWithoutFailingFile() throws {
        // Legacy feishu-schedules.json without `stats` and with an unknown future `lastRunOutcome`.
        let legacyTasksJSON = """
        [
          {
            "id": "legacy-task-1",
            "name": "Legacy Task",
            "prompt": "Check",
            "trigger": { "interval": { "minutes": 30 } },
            "lastRunOutcome": "some_future_outcome_v9"
          }
        ]
        """
        try legacyTasksJSON.write(
            to: tempDir.appendingPathComponent("feishu-schedules.json"),
            atomically: true,
            encoding: .utf8
        )

        // Legacy feishu-schedule-runs.json without scheduledFor/completedAt/runNumber,
        // plus one record with an unknown future outcome and one with new P3a fields.
        let legacyRunsJSON = """
        [
          {
            "detail": "Old dispatched run",
            "finishedAt": "2026-11-01T01:05:00Z",
            "id": "run-legacy-1",
            "outcome": "dispatched",
            "startedAt": "2026-11-01T01:00:00Z",
            "taskID": "legacy-task-1",
            "taskName": "Legacy Task",
            "triggerKind": "scheduled"
          },
          {
            "detail": "From newer Fugue version",
            "finishedAt": "2026-11-02T01:05:00Z",
            "id": "run-future-2",
            "outcome": "cancelled_by_future_version",
            "startedAt": "2026-11-02T01:00:00Z",
            "taskID": "legacy-task-1",
            "taskName": "Legacy Task",
            "triggerKind": "manual"
          },
          {
            "completedAt": "2026-11-03T01:10:00Z",
            "detail": "Completed run",
            "finishedAt": "2026-11-03T01:10:00Z",
            "id": "run-new-3",
            "outcome": "completed",
            "runNumber": 7,
            "scheduledFor": "2026-11-03T01:00:00Z",
            "startedAt": "2026-11-03T01:00:05Z",
            "taskID": "legacy-task-1",
            "taskName": "Legacy Task",
            "triggerKind": "scheduled"
          }
        ]
        """
        try legacyRunsJSON.write(
            to: tempDir.appendingPathComponent("feishu-schedule-runs.json"),
            atomically: true,
            encoding: .utf8
        )

        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        XCTAssertEqual(store.tasks.count, 1)
        let loadedTask = try XCTUnwrap(store.tasks.first)
        XCTAssertEqual(loadedTask.stats, .empty)
        XCTAssertEqual(loadedTask.lastRunOutcome, .failed, "Unknown future lastRunOutcome falls back safely to .failed")

        XCTAssertEqual(store.runs.count, 3, "Unknown outcome must not fail decoding of the entire runs file")
        XCTAssertEqual(store.runs[0].id, "run-legacy-1")
        XCTAssertEqual(store.runs[0].outcome, .dispatched)
        XCTAssertNil(store.runs[0].scheduledFor)
        XCTAssertNil(store.runs[0].completedAt)
        XCTAssertNil(store.runs[0].runNumber)

        XCTAssertEqual(store.runs[1].id, "run-future-2")
        XCTAssertEqual(store.runs[1].outcome, .failed, "Unknown future run outcome must degrade to .failed")

        XCTAssertEqual(store.runs[2].id, "run-new-3")
        XCTAssertEqual(store.runs[2].outcome, .completed)
        XCTAssertEqual(store.runs[2].runNumber, 7)
        XCTAssertNotNil(store.runs[2].scheduledFor)
        XCTAssertNotNil(store.runs[2].completedAt)

        XCTAssertTrue(store.activeRuns.isEmpty, "Missing active-runs file loads cleanly as empty")
    }

    @MainActor
    func testLegacySchedulesJSONWithoutMissedAlertDecodesAsTrue() throws {
        // Legacy JSON written before `missedAlert` existed (no `missedAlert` key).
        let legacyJSON = """
        [
          {
            "id": "legacy-task-1",
            "name": "Legacy Daily",
            "state": "active",
            "trigger": {
              "cron": {
                "expression": "0 9 * * 1-5",
                "timeZoneID": "Asia/Shanghai"
              }
            },
            "calendarDayType": "workday",
            "agent": "claude",
            "workingDirectory": "~",
            "prompt": "Check inbox",
            "target": "inherit",
            "deliveryMode": "launchAgent",
            "silent": false,
            "createdAt": "2026-11-01T09:00:00Z",
            "updatedAt": "2026-11-01T09:00:00Z"
          }
        ]
        """
        let schedulesFile = tempDir.appendingPathComponent("feishu-schedules.json")
        try Data(legacyJSON.utf8).write(to: schedulesFile)

        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        XCTAssertEqual(store.tasks.count, 1)
        let decoded = try XCTUnwrap(store.tasks.first)
        XCTAssertEqual(decoded.id, "legacy-task-1")
        XCTAssertTrue(decoded.missedAlert, "Legacy task JSON missing missedAlert must default to true")
    }

    @MainActor
    func testTasksWithoutPreconditionSilentAndTabCleanupDecode() throws {
        // Legacy tasks JSON missing precondition, silent, tabIdleCloseHours, stats.
        let legacyTasksJSON = """
        [
          {
            "id": "legacy-p3b-1",
            "name": "Old Task",
            "prompt": "Check logs",
            "trigger": { "interval": { "minutes": 60 } }
          }
        ]
        """
        try legacyTasksJSON.write(
            to: tempDir.appendingPathComponent("feishu-schedules.json"),
            atomically: true,
            encoding: .utf8
        )

        // Legacy runs JSON containing skipped_precondition alongside older minimal records.
        let legacyRunsJSON = """
        [
          {
            "detail": "skip: already ran",
            "finishedAt": "2026-11-30T08:00:00Z",
            "id": "run-precond-1",
            "outcome": "skipped_precondition",
            "startedAt": "2026-11-30T08:00:00Z",
            "taskID": "legacy-p3b-1",
            "taskName": "Old Task",
            "triggerKind": "scheduled"
          }
        ]
        """
        try legacyRunsJSON.write(
            to: tempDir.appendingPathComponent("feishu-schedule-runs.json"),
            atomically: true,
            encoding: .utf8
        )

        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        XCTAssertEqual(store.tasks.count, 1)
        let loaded = try XCTUnwrap(store.tasks.first)
        XCTAssertNil(loaded.precondition)
        XCTAssertFalse(loaded.silent)
        XCTAssertNil(loaded.tabIdleCloseHours)
        XCTAssertEqual(loaded.stats, .empty)
        XCTAssertEqual(store.runs.first?.outcome, .skippedPrecondition)
        XCTAssertEqual(store.runs.first?.detail, "skip: already ran")
    }

    @MainActor
    func testLegacyActiveRunsJSONWithoutDispatchedAtDecodesCleanly() throws {
        let paneID = UUID()
        let startedAt = Date(timeIntervalSince1970: 1_800_300_000)
        let iso = ISO8601DateFormatter().string(from: startedAt)
        let legacyActiveRunsJSON = """
        [
          {
            "runID": "run-legacy-active-1",
            "taskID": "task-legacy-1",
            "taskName": "Legacy Active",
            "paneID": "\(paneID.uuidString)",
            "startedAt": "\(iso)",
            "triggerKind": "scheduled",
            "hasObservedWorking": false
          }
        ]
        """
        try legacyActiveRunsJSON.write(
            to: tempDir.appendingPathComponent("feishu-schedule-active-runs.json"),
            atomically: true,
            encoding: .utf8
        )

        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        XCTAssertEqual(store.activeRuns.count, 1)
        let loaded = try XCTUnwrap(store.activeRuns.first)
        XCTAssertEqual(loaded.runID, "run-legacy-active-1")
        XCTAssertNil(loaded.dispatchedAt)
        XCTAssertFalse(loaded.hasObservedWorking)
    }

    @MainActor
    func testSettledTabsPersistenceRoundTripCorruptAndLegacyTolerance() throws {
        let fileURL = tempDir.appendingPathComponent("feishu-schedule-settled-tabs.json")

        // 1. Missing file -> empty list.
        let emptyStore = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        XCTAssertTrue(emptyStore.settledTabs.isEmpty)

        // 2. Round-trip persistence to disk file.
        let paneA = UUID()
        let paneB = UUID()
        let t0 = utcDate(2026, 12, 1, 8, 0, 0)
        let t1 = utcDate(2026, 12, 1, 8, 15, 0)
        let tMissing = utcDate(2026, 12, 1, 9, 0, 0)
        let entries = [
            FeishuScheduleSettledTab(
                runID: "run-a",
                taskID: "task-a",
                rootMessageID: "om_root_a",
                paneID: paneA,
                outcome: .completed,
                settledAt: t0,
                lastActivityAt: t1
            ),
            FeishuScheduleSettledTab(
                runID: "run-b",
                taskID: "task-b",
                rootMessageID: nil,
                paneID: paneB,
                outcome: .interrupted,
                settledAt: t0,
                lastActivityAt: t0,
                missingSince: tMissing
            )
        ]
        emptyStore.replaceSettledTabs(entries)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))

        let reloaded = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        XCTAssertEqual(reloaded.settledTabs, entries)

        // 3. Corrupt JSON file -> loads as empty list without throwing.
        try "{not-valid-json".write(to: fileURL, atomically: true, encoding: .utf8)
        let corruptStore = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        XCTAssertTrue(corruptStore.settledTabs.isEmpty)

        // 4. Wrong top-level JSON shape -> empty list.
        try "{\"unexpected\": true}".write(to: fileURL, atomically: true, encoding: .utf8)
        let wrongShapeStore = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        XCTAssertTrue(wrongShapeStore.settledTabs.isEmpty)

        // 5. Partial corruption + legacy minimal entry (missing optional lastActivityAt/rootMessageID/outcome/missingSince).
        let partialJSON = """
        [
          {
            "runID": "run-minimal",
            "taskID": "task-minimal",
            "paneID": "\(paneA.uuidString)",
            "settledAt": "2026-12-01T08:00:00Z"
          },
          {
            "broken": 123
          }
        ]
        """
        try partialJSON.write(to: fileURL, atomically: true, encoding: .utf8)
        let partialStore = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        XCTAssertEqual(partialStore.settledTabs.count, 1)
        let decodedMinimal = try XCTUnwrap(partialStore.settledTabs.first)
        XCTAssertEqual(decodedMinimal.runID, "run-minimal")
        XCTAssertEqual(decodedMinimal.taskID, "task-minimal")
        XCTAssertNil(decodedMinimal.rootMessageID)
        XCTAssertEqual(decodedMinimal.outcome, .completed)
        XCTAssertEqual(decodedMinimal.settledAt, t0)
        XCTAssertEqual(decodedMinimal.lastActivityAt, t0)
        XCTAssertNil(decodedMinimal.missingSince)

        // 6. UserDefaults-isolated storage round-trip (when storageDirectoryURL == nil and non-standard defaults).
        let udStore = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: nil)
        udStore.replaceSettledTabs(entries)
        let udReloaded = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: nil)
        XCTAssertEqual(udReloaded.settledTabs, entries)
    }
}
