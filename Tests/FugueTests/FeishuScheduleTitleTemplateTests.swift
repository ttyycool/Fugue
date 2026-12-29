import Foundation
import XCTest
@testable import Fugue

final class FeishuScheduleTitleTemplateTests: XCTestCase {
    override func tearDown() {
        Localization.shared.set(.english)
        super.tearDown()
    }

    private func makeDate(
        _ year: Int,
        _ month: Int,
        _ day: Int,
        _ hour: Int = 9,
        _ minute: Int = 5,
        _ second: Int = 30,
        timeZoneID: String = "Asia/Shanghai"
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

    func testRenderAllVariablesCaseInsensitiveAndCustomFormats() throws {
        let shanghai = TimeZone(identifier: "Asia/Shanghai")!
        // 2026-12-01 is Tuesday, ISO week 2026-W49.
        let instant = makeDate(2026, 12, 1, 9, 5, 30, timeZoneID: "Asia/Shanghai")

        let ctxEN = FeishuScheduleTitleTemplate.Context(
            taskName: "AI Daily",
            scheduledAt: instant,
            timeZone: shanghai,
            runNumber: 7,
            agentName: FeishuLauncherAgent.claude.displayName,
            language: .english
        )

        XCTAssertEqual(
            try FeishuScheduleTitleTemplate.render("⏰ {{name}} {{date}} {{time}} {{weekday}} {{week}} #{{run}} ({{agent}})", context: ctxEN),
            "⏰ AI Daily 2026-12-01 09:05 Tue 2026-W49 #7 (Claude Code)"
        )

        // Case-insensitive variable names, date offset + custom format, time format with colons.
        XCTAssertEqual(
            try FeishuScheduleTitleTemplate.render("{{NAME}} {{DATE:-1d|M月d日}} {{TIME|HH:mm:ss}} {{AGENT}}", context: ctxEN),
            "AI Daily 11月30日 09:05:30 Claude Code"
        )

        // Positive/zero/boundary date offsets.
        XCTAssertEqual(
            try FeishuScheduleTitleTemplate.render("{{date:+0d}} / {{date:+1d}} / {{date:+366d}} / {{date:-366d}}", context: ctxEN),
            "2026-12-01 / 2026-12-02 / 2027-12-02 / 2025-11-30"
        )
    }

    func testWeekdayFollowsAppLanguageInChineseAndEnglish() throws {
        let shanghai = TimeZone(identifier: "Asia/Shanghai")!
        // 2026-11-30 is Monday ... 2026-12-06 is Sunday.
        let expectedZH = ["周一", "周二", "周三", "周四", "周五", "周六", "周日"]
        let expectedEN = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]

        Localization.shared.set(.simplifiedChinese)
        for offset in 0..<7 {
            let date = makeDate(2026, 11, 30, 9, 0)
                .addingTimeInterval(TimeInterval(offset * 86_400))
            let ctx = FeishuScheduleTitleTemplate.Context(
                taskName: "T",
                scheduledAt: date,
                timeZone: shanghai,
                runNumber: 1,
                agentName: "Codex"
            )
            XCTAssertEqual(try FeishuScheduleTitleTemplate.render("{{weekday}}", context: ctx), expectedZH[offset])
        }

        Localization.shared.set(.english)
        for offset in 0..<7 {
            let date = makeDate(2026, 11, 30, 9, 0)
                .addingTimeInterval(TimeInterval(offset * 86_400))
            let ctx = FeishuScheduleTitleTemplate.Context(
                taskName: "T",
                scheduledAt: date,
                timeZone: shanghai,
                runNumber: 1,
                agentName: "Codex"
            )
            XCTAssertEqual(try FeishuScheduleTitleTemplate.render("{{weekday}}", context: ctx), expectedEN[offset])
        }
    }

    func testISOWeekCrossYearBoundariesAndOffsets() throws {
        let shanghai = TimeZone(identifier: "Asia/Shanghai")!
        func renderWeek(_ tpl: String, year: Int, month: Int, day: Int) throws -> String {
            let ctx = FeishuScheduleTitleTemplate.Context(
                taskName: "Weekly",
                scheduledAt: makeDate(year, month, day, 10, 0, 0, timeZoneID: "Asia/Shanghai"),
                timeZone: shanghai,
                runNumber: 1,
                agentName: "Claude Code"
            )
            return try FeishuScheduleTitleTemplate.render(tpl, context: ctx)
        }

        XCTAssertEqual(try renderWeek("{{week}}", year: 2026, month: 12, day: 31), "2026-W53")
        XCTAssertEqual(try renderWeek("{{week}}", year: 2027, month: 1, day: 1), "2026-W53")
        XCTAssertEqual(try renderWeek("{{week}}", year: 2027, month: 1, day: 3), "2026-W53")
        XCTAssertEqual(try renderWeek("{{week}}", year: 2027, month: 1, day: 4), "2027-W01")

        // Week offsets across the year boundary.
        XCTAssertEqual(try renderWeek("{{week:-1w}}", year: 2027, month: 1, day: 4), "2026-W53")
        XCTAssertEqual(try renderWeek("{{week:+1w}}", year: 2026, month: 12, day: 31), "2027-W01")
    }

    func testValidationRejectsInvalidTemplatesAndNamesOffendingPlaceholder() {
        let invalidCases: [(template: String, expectedFragment: String)] = [
            ("Hello {{unknown}}", "{{unknown}}"),
            ("Unclosed {{date", "{{date"),
            ("Extra close date}}", "}}"),
            ("Nested {{a {{b}}}}", "{{a "),
            ("Empty {{}}", "{{}}"),
            ("Blank {{   }}", "{{   }}"),
            ("Bad date offset {{date:1d}}", "{{date:1d}}"),
            ("Bad date unit {{date:+1w}}", "{{date:+1w}}"),
            ("Date offset > 366 {{date:+367d}}", "{{date:+367d}}"),
            ("Date offset < -366 {{date:-400d}}", "{{date:-400d}}"),
            ("Empty format {{date|}}", "{{date|}}"),
            ("Unsupported arg on name {{name:+1d}}", "{{name:+1d}}"),
            ("Unsupported format on name {{name|upper}}", "{{name|upper}}"),
            ("Unsupported arg on time {{time:+1h}}", "{{time:+1h}}"),
            ("Unsupported arg on weekday {{weekday:+1d}}", "{{weekday:+1d}}"),
            ("Unsupported format on week {{week|YYYY}}", "{{week|YYYY}}"),
            ("Bad week unit {{week:-1d}}", "{{week:-1d}}"),
            ("Week offset out of range {{week:+54w}}", "{{week:+54w}}"),
            ("Unsupported format on run {{run|02d}}", "{{run|02d}}"),
            ("Unsupported arg on agent {{agent:short}}", "{{agent:short}}")
        ]

        for item in invalidCases {
            XCTAssertThrowsError(try FeishuScheduleTitleTemplate.validate(item.template), "Expected error for \(item.template)") { error in
                XCTAssertTrue(
                    error.localizedDescription.contains(item.expectedFragment),
                    "Error '\(error.localizedDescription)' should reference '\(item.expectedFragment)' for template '\(item.template)'"
                )
            }
        }

        // Single braces are literal characters, not template syntax errors.
        XCTAssertNoThrow(try FeishuScheduleTitleTemplate.validate("{literal} {{name}} [ok]"))
    }

    func testTruncationEmptyFallbackAndCronTimeZonePreview() throws {
        let utc = TimeZone(identifier: "UTC")!
        let tokyo = TimeZone(identifier: "Asia/Tokyo")!
        // 2026-12-01 23:30 UTC is 2026-12-02 08:30 Asia/Tokyo.
        let instant = makeDate(2026, 12, 1, 23, 30, 0, timeZoneID: "UTC")

        // Trimming whitespace and truncating over 120 characters with ellipsis.
        let longName = String(repeating: "A", count: 130)
        let longCtx = FeishuScheduleTitleTemplate.Context(
            taskName: longName,
            scheduledAt: instant,
            timeZone: utc,
            runNumber: 1,
            agentName: "Claude Code"
        )
        let renderedLong = try FeishuScheduleTitleTemplate.render("   {{name}}   ", context: longCtx)
        XCTAssertEqual(renderedLong.count, 120)
        XCTAssertTrue(renderedLong.hasSuffix("…"))
        XCTAssertEqual(renderedLong, String(repeating: "A", count: 119) + "…")

        // Exactly 120 characters is NOT truncated.
        let exact120 = String(repeating: "B", count: 120)
        let exactCtx = FeishuScheduleTitleTemplate.Context(
            taskName: exact120,
            scheduledAt: instant,
            timeZone: utc,
            runNumber: 1,
            agentName: "Claude Code"
        )
        XCTAssertEqual(try FeishuScheduleTitleTemplate.render("{{name}}", context: exactCtx), exact120)

        // Empty rendered result falls back to task name.
        let emptyCtx = FeishuScheduleTitleTemplate.Context(
            taskName: "Fallback Task",
            scheduledAt: instant,
            timeZone: utc,
            runNumber: 1,
            agentName: "Claude Code"
        )
        XCTAssertEqual(try FeishuScheduleTitleTemplate.render("   \n\t  ", context: emptyCtx), "Fallback Task")

        // Task preview honors cron trigger's timeZoneID (Asia/Tokyo vs UTC).
        let tokyoTask = FeishuScheduledTask(
            id: "task-tz-1",
            name: "Tokyo Report",
            trigger: .cron(expression: "30 8 * * *", timeZoneID: tokyo.identifier),
            agent: .claude,
            prompt: "report",
            titleTemplate: "{{name}} {{date}} {{time}} #{{run}}"
        )
        XCTAssertEqual(
            FeishuScheduleTitleTemplate.preview(for: tokyoTask, nextRunAt: instant, nextRunNumber: 3),
            "Tokyo Report 2026-12-02 08:30 #3"
        )

        // Task with nil titleTemplate uses the supplied global default template.
        let defaultTplTask = FeishuScheduledTask(
            id: "task-tz-2",
            name: "Global Default Task",
            trigger: .cron(expression: "30 23 * * *", timeZoneID: utc.identifier),
            agent: .codex,
            prompt: "check"
        )
        XCTAssertEqual(
            FeishuScheduleTitleTemplate.preview(
                for: defaultTplTask,
                nextRunAt: instant,
                defaultTemplate: FeishuBridgePreferences.defaultScheduleTitleTemplate
            ),
            "⏰ Global Default Task 2026-12-01"
        )
    }
}
