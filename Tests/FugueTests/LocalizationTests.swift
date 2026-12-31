import AppKit
import FugueCodingAgents
import FugueServerSettingsKit
import SwiftUI
import FugueSettingsUI
import XCTest
@testable import Fugue

final class LocalizationTests: XCTestCase {
    override func tearDown() {
        Localization.shared.set(.english)
        super.tearDown()
    }

    func testChineseTableTranslatesInterfaceTextAndEnglishLeavesItAlone() {
        Localization.shared.set(.english)
        XCTAssertEqual(L("Font size"), "Font size")
        XCTAssertEqual(L("Skill: Current"), "Skill: Current")
        Localization.shared.set(.simplifiedChinese)
        XCTAssertEqual(L("Font size"), "字号")
        XCTAssertEqual(L("New Tab"), "新建标签页")
        XCTAssertEqual(L("Settings"), "设置")
        XCTAssertEqual(L("Import Theme"), "导入主题")
        XCTAssertEqual(L("Skill: Current"), "技能：已安装")
        XCTAssertEqual(L("Hook: Current"), "钩子：已安装")
        XCTAssertEqual(L("Customize…"), "自定…")
        XCTAssertEqual(L("A string nobody translated"), "A string nobody translated")
        XCTAssertEqual(L(format: "%d results", 3), "3 个结果")
        XCTAssertFalse(Localization.shared.chinese.values.contains { $0.contains("程序坊") }, "Dock is 程序坞")
    }

    func testSearchableTextHoldsBothLanguagesOnlyWhenTranslated() {
        Localization.shared.set(.english)
        XCTAssertEqual(Localization.shared.searchable("Font size"), "Font size")
        Localization.shared.set(.simplifiedChinese)
        XCTAssertEqual(Localization.shared.searchable("Font size"), "字号 Font size")
    }

    func testSettingsSearchFindsSettingsByTheirChineseNamesAndStillByEnglish() {
        Localization.shared.set(.simplifiedChinese)
        let navigation = SettingsNavigation()
        navigation.query = "字号"
        XCTAssertEqual(navigation.results.first?.id, "font-size")
        navigation.query = "font size"
        XCTAssertTrue(navigation.results.contains { $0.id == "font-size" })
        navigation.query = "光标"
        XCTAssertTrue(navigation.results.contains { $0.id == "cursor" })
        XCTAssertTrue(navigation.resultPages.contains(.terminal))
    }

    func testSettingsSearchFindsTheLanguageSettingInEitherLanguage() {
        for language in [AppLanguage.english, .simplifiedChinese] {
            Localization.shared.set(language)
            let navigation = SettingsNavigation()
            for query in ["language", "语言", "中文"] {
                navigation.query = query
                XCTAssertEqual(navigation.results.first?.id, "language", "\(language) \(query)")
            }
            XCTAssertEqual(navigation.results.first?.page, .interface)
        }
    }

    func testPaletteSearchMatchesTranslatedTitlesAndKeywords() {
        Localization.shared.set(.simplifiedChinese)
        let keywords = PaletteSearch.localizedKeywords("Split Pane Right", ["pane split terminal divide new right"])
        XCTAssertTrue(keywords.contains("Split Pane Right"))
        XCTAssertNotNil(PaletteSearch.score(title: L("Split Pane Right"), keywords: keywords, query: "拆分"))
        XCTAssertNotNil(PaletteSearch.score(title: L("Split Pane Right"), keywords: keywords, query: "split right"))
        Localization.shared.set(.english)
        XCTAssertEqual(PaletteSearch.localizedKeywords("Split Pane Right", ["a b"]), ["a b"])
    }

    /// Errors whose text goes to the screen as a variable, which SwiftUI does not look up: they are
    /// translated where they are made.
    func testErrorsAreInChineseOnAChineseInterface() throws {
        let language = Localization.shared.language
        defer { Localization.shared.set(language) }
        func texts() throws -> [String] {
            var out: [String] = []
            func fails(_ body: () throws -> Void) { do { try body(); XCTFail("no error") } catch { out.append(error.localizedDescription) } }
            fails { _ = try TerminalLaunchCommand.parse("vim 'open") }
            fails { _ = try FeishuCronExpression("* * *") }
            out.append(FeishuWorkCalendarDefinition.ValidationError.invalidDate("2026-13-01").localizedDescription)
            out.append(FeishuWorkCalendarUpdateValidationError.yearMismatch(expected: 2026, actual: 2025).localizedDescription)
            fails { _ = try ThemeImporter.read(FileManager.default.temporaryDirectory) }
            out.append(serverStateText("reconnecting (attempt 3)", L))
            return out
        }
        Localization.shared.set(.english)
        XCTAssertEqual(try texts(), [
            "Close the quote in the startup command.",
            "Cron expression must have 5 fields (minute hour day month weekday); found 3.",
            "Invalid calendar date: 2026-13-01",
            "Holiday data year mismatch: expected 2026, got 2025",
            "Choose a Ghostty theme or an iTerm color file.",
            "reconnecting (attempt 3)",
        ])
        Localization.shared.set(.simplifiedChinese)
        XCTAssertEqual(try texts(), [
            "请闭合启动命令中的引号。",
            "Cron 表达式必须有 5 个字段（分 时 日 月 周），当前有 3 个。",
            "日历中的日期无效：2026-13-01",
            "节假日数据的年份不符：应为 2026，实际为 2025",
            "选取 Ghostty 主题或 iTerm 颜色文件。",
            "正在重连",
        ])
    }

    func testLanguagePreferencePersistsAndSystemResolves() {
        XCTAssertEqual(AppLanguage(rawValue: "zh-Hans"), .simplifiedChinese)
        XCTAssertEqual(AppLanguage.english.resolved, .english)
        XCTAssertTrue([AppLanguage.english, .simplifiedChinese].contains(AppLanguage.system.resolved))
        XCTAssertEqual(AppLanguage.simplifiedChinese.locale.identifier, "zh-Hans")
        XCTAssertEqual(AppLanguage.simplifiedChinese.label, "简体中文")
    }

    func testChineseStringsFileHasNoDuplicateKeysOrCorruptEntries() throws {
        let url = try XCTUnwrap(SharedResources.chineseStringsURL)
        let contents = try String(contentsOf: url, encoding: .utf8)
        let entryRegex = try NSRegularExpression(pattern: #"^"((?:[^"\\]|\\.)*)"\s*=\s*"((?:[^"\\]|\\.)*)"\s*;\s*$"#)
        var seen: [String: Int] = [:]
        var duplicates: [(String, Int, Int)] = []
        var corrupt: [(Int, String)] = []
        for (index, rawLine) in contents.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            let lineNumber = index + 1
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("/*") || line.hasPrefix("//") || line.hasPrefix("*") { continue }
            let range = NSRange(line.startIndex..<line.endIndex, in: line)
            guard let match = entryRegex.firstMatch(in: line, options: [], range: range),
                  let keyRange = Range(match.range(at: 1), in: line) else {
                corrupt.append((lineNumber, line))
                continue
            }
            let key = String(line[keyRange])
            if let prior = seen[key] {
                duplicates.append((key, prior, lineNumber))
            } else {
                seen[key] = lineNumber
            }
            if key.hasPrefix(") ") || key.contains("$0.") || key.hasPrefix("^python[") {
                corrupt.append((lineNumber, key))
            }
        }
        XCTAssertTrue(duplicates.isEmpty, "Duplicate keys found in Localizable.strings: \(duplicates)")
        XCTAssertTrue(corrupt.isEmpty, "Corrupt entries found in Localizable.strings: \(corrupt)")

        Localization.shared.set(.simplifiedChinese)
        XCTAssertEqual(L("Current"), "当前", "\"Current\" must not be overwritten by \"当前群\"")
        XCTAssertEqual(L("Off"), "关闭", "\"Off\" must not be overwritten by a duplicate entry")
        XCTAssertEqual(L("Unavailable"), "不可用", "\"Unavailable\" must not be overwritten by a duplicate entry")
        XCTAssertEqual(L("Copy Link"), "拷贝链接")
        XCTAssertEqual(L("Usage"), "用量")
        XCTAssertEqual(L("New Session Directory & Name"), "新建会话目录与名称")
    }

    func testLocalizationConcurrentReadsAndLanguageSwitchesAreThreadSafe() {
        let group = DispatchGroup()
        let queue = DispatchQueue(label: "fugue.l10n.concurrency.test", attributes: .concurrent)
        for i in 0..<8 {
            group.enter()
            queue.async {
                for j in 0..<200 {
                    if i == 0 {
                        Localization.shared.set(j.isMultiple(of: 2) ? .simplifiedChinese : .english)
                    } else {
                        let translated = L("Font size")
                        XCTAssertTrue(translated == "Font size" || translated == "字号")
                        _ = Localization.shared.searchable("Settings")
                        _ = L(format: "%d results", j)
                    }
                }
                group.leave()
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
    }

    @MainActor
    func testCursorCodingAgentAndLiveTitlesAreNotTranslatedToTerminalCursorWord() {
        Localization.shared.set(.simplifiedChinese)
        XCTAssertEqual(L("Cursor"), "光标", "Terminal cursor UI label still translates to 光标")
        XCTAssertEqual(
            CodingAgent.cursor.label,
            "Cursor",
            "CodingAgent.cursor brand name must stay verbatim in Simplified Chinese"
        )

        let entry = TabHoverPaneEntry(
            id: UUID(),
            title: "Cursor",
            path: "",
            programName: "cursor",
            focused: true,
            statusState: 0,
            statusLabel: "",
            hasStatus: false
        )
        let content = TabHoverCardContent(title: "Cursor", path: "", entries: [entry])
        let makeWidth: () -> CGFloat = {
            NSHostingView(
                rootView: TabHoverCardView(
                    content: content,
                    dark: false,
                    themeRecord: nil,
                    interfaceAppearance: .standard,
                    onHoverCard: { _ in },
                    onSelectPane: { _ in },
                    minWidth: 1
                )
            ).fittingSize.width
        }

        Localization.shared.set(.english)
        let englishWidth = makeWidth()
        Localization.shared.set(.simplifiedChinese)
        let chineseWidth = makeWidth()
        XCTAssertEqual(
            chineseWidth,
            englishWidth,
            accuracy: 0.5,
            "TabHoverCardView must render live pane title \"Cursor\" verbatim instead of translating it to \"光标\""
        )
    }

    func testTopicRoutingSettingsSearchAndChineseStrings() {
        Localization.shared.set(.simplifiedChinese)
        XCTAssertEqual(L("Topic Routing"), "话题去向")
        XCTAssertEqual(L("Manage Topic Routing…"), "管理话题去向…")
        XCTAssertEqual(L("Apply to Existing"), "应用到已有 tab")

        let navigation = SettingsNavigation()
        for query in ["话题去向", "默认群", "topic routing"] {
            navigation.query = query
            XCTAssertTrue(
                navigation.results.contains { $0.id == "feishu-topic-routing" && $0.page == .integrations },
                "Settings search should find Topic Routing for query: \(query)"
            )
        }
    }
}
