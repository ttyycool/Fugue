import AppKit
import SwiftUI
import XCTest
@testable import Fugue
import FugueTestDefaults

final class FeishuScheduleSettingsPolishTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        if ProcessInfo.processInfo.environment["FUGUE_BACKGROUND_FIXTURE"] == "1" {
            _ = NSApplication.shared.setActivationPolicy(.prohibited)
        }
        Localization.shared.set(.english)
        suiteName = TestDefaults.name("local.fugue.schedule-settings-polish-p17.\(UUID().uuidString)")
        defaults = TestDefaults.suite(suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-schedule-polish-p17-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        Localization.shared.set(.english)
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    // MARK: - Helpers

    private func shanghaiDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 9, _ minute: Int = 0) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return cal.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    // MARK: - 1. Logic Tests: Delete Confirmation Copy & Run History Retention

    @MainActor
    func testDeleteConfirmationIncludesTaskNameAndRunHistoryRetentionInEnglishAndChinese() throws {
        let taskName = "NoteBook 每日笔记简报（工作日）"

        Localization.shared.set(.english)
        let en = FeishuScheduleDisplayHelpers.deleteConfirmation(taskName: taskName)
        XCTAssertTrue(en.title.contains(taskName), "English title must include task name: \(en.title)")
        XCTAssertTrue(en.message.localizedCaseInsensitiveContains("run history is kept"), "English message must state run history is kept: \(en.message)")
        XCTAssertEqual(en.confirmLabel, "Delete")
        XCTAssertEqual(en.cancelLabel, "Cancel")

        let enBlank = FeishuScheduleDisplayHelpers.deleteConfirmation(taskName: "   ")
        XCTAssertTrue(enBlank.title.contains("Untitled Task"))

        Localization.shared.set(.simplifiedChinese)
        let zh = FeishuScheduleDisplayHelpers.deleteConfirmation(taskName: taskName)
        XCTAssertTrue(zh.title.contains(taskName), "Chinese title must include task name: \(zh.title)")
        XCTAssertTrue(zh.message.contains("运行记录会保留"), "Chinese message must state run history is kept: \(zh.message)")
        XCTAssertEqual(zh.confirmLabel, "删除")
        XCTAssertEqual(zh.cancelLabel, "取消")

        let zhBlank = FeishuScheduleDisplayHelpers.deleteConfirmation(taskName: "")
        XCTAssertTrue(zhBlank.title.contains("未命名任务"))

        // Verify the statement against real FeishuScheduleEngine.deleteTask behavior:
        // deleting a task removes the task while retaining historical run records.
        let store = FeishuScheduleStore(defaults: defaults, storageDirectoryURL: tempDir)
        let engine = FeishuScheduleEngine(store: store) { _, _, _ in
            FeishuScheduleEngine.DispatchResult(outcome: .completed, detail: "ok")
        }
        engine.calendarFileURL = nil
        let task = try engine.addTask(
            name: taskName,
            trigger: .cron(expression: "30 9 * * 1-5", timeZoneID: "Asia/Shanghai"),
            prompt: "Run brief"
        )
        store.appendRun(FeishuScheduleRunRecord(
            taskID: task.id,
            taskName: task.name,
            startedAt: shanghaiDate(2026, 12, 1, 9, 30),
            finishedAt: shanghaiDate(2026, 12, 1, 9, 31),
            runNumber: 1,
            triggerKind: .scheduled,
            outcome: .completed,
            detail: "done"
        ))
        XCTAssertEqual(store.runs.count, 1)

        let deleted = engine.deleteTask(idOrName: task.id)
        XCTAssertEqual(deleted?.id, task.id)
        XCTAssertTrue(store.tasks.isEmpty)
        XCTAssertEqual(store.runs.count, 1, "deleteTask must retain existing run history")
        XCTAssertEqual(store.runs.first?.taskID, task.id)
    }

    // MARK: - 2. Logic Tests: Group Chat Name Resolution

    func testResolveGroupChatHandlesMatchedNotFoundEmptyAndWhitespace() {
        let chats = [
            FeishuDiscoveredChat(id: "oc_sched_group_1", name: "Fugue 定时任务"),
            FeishuDiscoveredChat(id: "oc_unnamed_group", name: "   ")
        ]

        // Empty / whitespace -> .empty (no caption)
        XCTAssertEqual(
            FeishuScheduleDisplayHelpers.resolveGroupChat(chatID: "", discoveredChats: chats),
            .empty
        )
        XCTAssertNil(
            FeishuScheduleDisplayHelpers.resolveGroupChat(chatID: "   \n ", discoveredChats: chats).captionText
        )

        // Matched (trims input whitespace)
        let matched = FeishuScheduleDisplayHelpers.resolveGroupChat(
            chatID: "  oc_sched_group_1  ",
            discoveredChats: chats
        )
        XCTAssertEqual(matched, .matched(name: "Fugue 定时任务"))

        Localization.shared.set(.english)
        XCTAssertEqual(matched.captionText, "Group: Fugue 定时任务")
        Localization.shared.set(.simplifiedChinese)
        XCTAssertEqual(matched.captionText, "群：Fugue 定时任务")

        // Unknown ID -> .notFound
        let missing = FeishuScheduleDisplayHelpers.resolveGroupChat(
            chatID: "oc_unknown_999",
            discoveredChats: chats
        )
        XCTAssertEqual(missing, .notFound)

        Localization.shared.set(.english)
        XCTAssertEqual(missing.captionText, "Not found in discovered groups")
        Localization.shared.set(.simplifiedChinese)
        XCTAssertEqual(missing.captionText, "未在已发现的群里找到这个 ID")

        // Discovered chat with blank name -> .notFound (no group name available)
        XCTAssertEqual(
            FeishuScheduleDisplayHelpers.resolveGroupChat(chatID: "oc_unnamed_group", discoveredChats: chats),
            .notFound
        )
    }

    // MARK: - 3. Logic Tests: Work Calendar Detail Deduplication

    func testCalendarAutoUpdateDetailDisplaySuppressesRedundantCoverageAndKeepsExtraInfo() {
        // 1. Empty / neverChecked -> nil
        XCTAssertNil(
            FeishuScheduleDisplayHelpers.calendarAutoUpdateDetailToDisplay(
                FeishuWorkCalendarAutoUpdateStatus(
                    enabled: true,
                    lastCheckedAt: nil,
                    outcome: .neverChecked,
                    detail: "",
                    currentCoverageEnd: "2027-12-31"
                )
            )
        )

        // 2. upToDate with standard English coverage-only detail -> nil
        XCTAssertNil(
            FeishuScheduleDisplayHelpers.calendarAutoUpdateDetailToDisplay(
                FeishuWorkCalendarAutoUpdateStatus(
                    enabled: true,
                    lastCheckedAt: shanghaiDate(2026, 12, 2, 10, 0),
                    outcome: .upToDate,
                    detail: "CN work calendar already covers through 2027-12-31.",
                    currentCoverageEnd: "2027-12-31"
                )
            )
        )

        // 3. upToDate with persisted Chinese coverage-only detail (even when UI is English) -> nil
        Localization.shared.set(.english)
        XCTAssertNil(
            FeishuScheduleDisplayHelpers.calendarAutoUpdateDetailToDisplay(
                FeishuWorkCalendarAutoUpdateStatus(
                    enabled: true,
                    lastCheckedAt: shanghaiDate(2026, 12, 2, 10, 0),
                    outcome: .upToDate,
                    detail: "中国法定工作日历已覆盖至 2027-12-31。",
                    currentCoverageEnd: "2027-12-31"
                )
            )
        )

        // 4. upToDate with extra reminder info (e.g. expiring soon) -> shown
        let reminder = "Work calendar expires in 14 days."
        XCTAssertEqual(
            FeishuScheduleDisplayHelpers.calendarAutoUpdateDetailToDisplay(
                FeishuWorkCalendarAutoUpdateStatus(
                    enabled: true,
                    lastCheckedAt: shanghaiDate(2027, 12, 17, 10, 0),
                    outcome: .upToDate,
                    detail: reminder,
                    currentCoverageEnd: "2027-12-31"
                )
            ),
            reminder
        )

        // 5. updated to new year -> shown
        let updatedDetail = "已更新 2028 年中国法定工作日历（覆盖至 2028-12-31）。"
        XCTAssertEqual(
            FeishuScheduleDisplayHelpers.calendarAutoUpdateDetailToDisplay(
                FeishuWorkCalendarAutoUpdateStatus(
                    enabled: true,
                    lastCheckedAt: shanghaiDate(2027, 11, 10, 10, 0),
                    outcome: .updated,
                    detail: updatedDetail,
                    currentCoverageEnd: "2028-12-31",
                    updatedYears: [2028]
                )
            ),
            updatedDetail
        )

        // 6. notPublished (pending year) -> shown
        let pendingDetail = "2028 年节假日数据尚未发布。"
        XCTAssertEqual(
            FeishuScheduleDisplayHelpers.calendarAutoUpdateDetailToDisplay(
                FeishuWorkCalendarAutoUpdateStatus(
                    enabled: true,
                    lastCheckedAt: shanghaiDate(2027, 10, 1, 10, 0),
                    outcome: .notPublished,
                    detail: pendingDetail,
                    currentCoverageEnd: "2027-12-31",
                    pendingYears: [2028]
                )
            ),
            pendingDetail
        )

        // 7. failed / validationFailed -> shown
        XCTAssertEqual(
            FeishuScheduleDisplayHelpers.calendarAutoUpdateDetailToDisplay(
                FeishuWorkCalendarAutoUpdateStatus(
                    enabled: true,
                    lastCheckedAt: shanghaiDate(2027, 11, 1, 10, 0),
                    outcome: .failed,
                    detail: "The Internet connection appears to be offline.",
                    currentCoverageEnd: "2027-12-31"
                )
            ),
            "The Internet connection appears to be offline."
        )
        XCTAssertEqual(
            FeishuScheduleDisplayHelpers.calendarAutoUpdateDetailToDisplay(
                FeishuWorkCalendarAutoUpdateStatus(
                    enabled: true,
                    lastCheckedAt: shanghaiDate(2027, 11, 1, 10, 0),
                    outcome: .validationFailed,
                    detail: "Discarded invalid holiday data (2028: year mismatch).",
                    currentCoverageEnd: "2027-12-31"
                )
            ),
            "Discarded invalid holiday data (2028: year mismatch)."
        )

        // 8. disabled with boilerplate text -> nil; disabled with extra notice -> shown
        XCTAssertNil(
            FeishuScheduleDisplayHelpers.calendarAutoUpdateDetailToDisplay(
                FeishuWorkCalendarAutoUpdateStatus(
                    enabled: false,
                    lastCheckedAt: shanghaiDate(2026, 12, 2, 10, 0),
                    outcome: .disabled,
                    detail: "Automatic work calendar updates are disabled.",
                    currentCoverageEnd: "2027-12-31"
                )
            )
        )
        XCTAssertNil(
            FeishuScheduleDisplayHelpers.calendarAutoUpdateDetailToDisplay(
                FeishuWorkCalendarAutoUpdateStatus(
                    enabled: false,
                    lastCheckedAt: shanghaiDate(2026, 12, 2, 10, 0),
                    outcome: .disabled,
                    detail: "工作日历自动更新已关闭。",
                    currentCoverageEnd: "2027-12-31"
                )
            )
        )
        XCTAssertEqual(
            FeishuScheduleDisplayHelpers.calendarAutoUpdateDetailToDisplay(
                FeishuWorkCalendarAutoUpdateStatus(
                    enabled: false,
                    lastCheckedAt: shanghaiDate(2027, 12, 20, 10, 0),
                    outcome: .disabled,
                    detail: "日历将于 11 天后到期。",
                    currentCoverageEnd: "2027-12-31"
                )
            ),
            "日历将于 11 天后到期。"
        )
    }

    // MARK: - 4. Logic Tests: Combined Metadata & Timing Lines

    func testTaskMetadataAndTimingLinesCombineFieldsCleanly() {
        Localization.shared.set(.simplifiedChinese)
        let chats = [FeishuDiscoveredChat(id: "oc_group_daily", name: "Fugue 定时任务")]

        let cronTask = FeishuScheduledTask(
            id: "11112222-3333-4444-5555-666677778888",
            name: "NoteBook 每日笔记简报（工作日）",
            state: .active,
            trigger: .cron(expression: "30 9 * * 1-5", timeZoneID: "Asia/Shanghai"),
            calendarID: "cn",
            calendarDayType: .workday,
            prompt: "summary",
            target: .inherit,
            lastRunAt: shanghaiDate(2026, 12, 2, 9, 30),
            lastRunOutcome: .completed,
            nextRunAt: shanghaiDate(2026, 12, 3, 9, 30)
        )

        let meta = FeishuScheduleDisplayHelpers.taskMetadataLine(
            task: cronTask,
            runtimeTimeZoneID: "Asia/Shanghai",
            defaultTarget: .group(chatID: "oc_group_daily"),
            discoveredChats: chats
        )
        XCTAssertEqual(meta.schedulePart, "30 9 * * 1-5 (Asia/Shanghai) · cn/工作日")
        XCTAssertTrue(meta.targetPart.contains("Fugue 定时任务"))
        XCTAssertEqual(meta.combinedText, "\(meta.schedulePart) · \(meta.targetPart)")
        XCTAssertFalse(meta.combinedText.contains("…"))

        // Interval trigger appends runtime time zone because displaySummary has no "(tz)".
        let intervalTask = FeishuScheduledTask(
            id: "22223333-4444-5555-6666-777788889999",
            name: "Heartbeat",
            state: .active,
            trigger: .interval(minutes: 30),
            calendarID: nil,
            prompt: "ping",
            target: .direct
        )
        let intervalMeta = FeishuScheduleDisplayHelpers.taskMetadataLine(
            task: intervalTask,
            runtimeTimeZoneID: "Asia/Shanghai",
            defaultTarget: .direct,
            discoveredChats: chats
        )
        XCTAssertTrue(intervalMeta.schedulePart.contains("Asia/Shanghai"))
        XCTAssertTrue(intervalMeta.targetPart.contains("私聊"))

        // Timing line with outcome vs never run
        let timing = FeishuScheduleDisplayHelpers.taskTimingLine(task: cronTask)
        XCTAssertTrue(timing.nextPart.contains("下次"))
        XCTAssertTrue(timing.lastPart.contains("上次"))
        XCTAssertTrue(timing.lastPart.contains("已完成"))
        XCTAssertEqual(timing.lastOutcome, FeishuScheduleRunRecord.Outcome.completed)
        XCTAssertEqual(timing.combinedText, "\(timing.nextPart) · \(timing.lastPart)")

        let neverTiming = FeishuScheduleDisplayHelpers.taskTimingLine(task: intervalTask)
        XCTAssertTrue(neverTiming.lastPart.contains("从不"))
        XCTAssertNil(neverTiming.lastOutcome)
    }

    /// The fields of the rows inside Advanced, by placeholder: Target Chat ID and the card footer script.
    private static let targetChatField = "ou_… / oc_…"
    private static let footerScriptField = "~/.fugue/scripts/card-footer.sh"

    /// The rows that were removed from Settings › Integrations are not found by Settings search.
    func testSettingsSearchNoLongerListsTheRemovedIntegrationsRows() {
        let navigation = SettingsNavigation()
        let removed = ["local-control", "feishu-flat-group-auto-rename", "feishu-multi-bot-policy", "feishu-card-usage",
                       "feishu-reply-timing", "feishu-user-oauth-keepalive"]
        for query in ["command channel", "rename", "primary bot", "usage", "quota", "timing", "keepalive", "skip permission",
                      "feishu", "飞书", "web terminal", "本地命令通道", "保活"] {
            navigation.query = query
            let found = navigation.results.map(\.id).filter(removed.contains)
            XCTAssertTrue(found.isEmpty, "\(query) still finds \(found)")
        }
    }
}
