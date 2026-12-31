import XCTest
import FugueCodingAgents
import FugueControlProtocol
import FugueSettingsUI
@testable import Fugue
@testable import FugueServerSettingsKit

/// Ties the shared server settings pages (FugueServerSettingsKit, shown by the Terminal's Settings,
/// Fugue Agents and the menu bar helper) to the Terminal code they still stand next to: the kit
/// cannot link the Terminal's code, so its wording, validators and parsers are copies.
///
/// - a string both translate reads the same in Simplified Chinese (the Terminal's table still
///   holds the pages' strings: its search, the Feishu commands and the title previews use them);
/// - the pages are in the same order under the same names, with the same art;
/// - what the kit's editor and dialog take and refuse is what the Terminal's engine, title
///   template, work calendar and `RemoteHostManager` take and refuse, in the same words;
/// - a result of the Terminal's Settings search on one of these pages names a section or row
///   the shared page has, so choosing it still lands there.
final class ServerSettingsDriftTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// The Terminal's Simplified Chinese table, read from the source tree.
    private func terminalTable() throws -> [String: String] {
        let url = Self.root.appendingPathComponent("Sources/Fugue/Localization/zh-Hans.lproj/Localizable.strings")
        return try XCTUnwrap(NSDictionary(contentsOf: url) as? [String: String])
    }

    /// The string literals of `text` without interpolation, unescaped.
    private func literals(in text: String) -> Set<String> {
        let pattern = try! NSRegularExpression(pattern: "\"((?:[^\"\\\\\\n]|\\\\.)*)\"")
        var out = Set<String>()
        let ns = text as NSString
        for match in pattern.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let raw = ns.substring(with: match.range(at: 1))
            if raw.contains("\\(") {
                // An interpolated string: keep the literals inside its interpolations.
                out.formUnion(literals(in: raw.replacingOccurrences(of: "\\\"", with: "\"")))
                continue
            }
            out.insert(raw.replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\n", with: "\n")
                .replacingOccurrences(of: "\\\\", with: "\\"))
        }
        return out
    }

    private func kitLiterals() throws -> Set<String> {
        let folder = Self.root.appendingPathComponent("Sources/FugueServerSettingsKit")
        var out = Set<String>()
        let files = try XCTUnwrap(FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil))
        for case let file as URL in files where file.pathExtension == "swift" && !file.path.contains("/Localization/") {
            out.formUnion(literals(in: try String(contentsOf: file, encoding: .utf8)))
        }
        return out
    }

    func testSharedStringsReadTheSameInChinese() throws {
        let table = try terminalTable()
        let tables = [ServerSettingsStrings.zhHans, ServerSettingsStrings.zhHansParity, ServerSettingsStrings.zhHansPermissions,
                      ServerSettingsStrings.zhHansLook, ServerSettingsStrings.zhHansTerminal]
        var shared = 0
        for kit in tables {
            for (english, chinese) in kit {
                guard let terminal = table[english] else { continue }
                shared += 1
                XCTAssertEqual(chinese, terminal, "“\(english)” is worded differently in the Terminal's Settings")
            }
        }
        XCTAssertGreaterThan(shared, 300, "the two tables share most of their strings")

        // Every string of the kit's sources that the Terminal translates is translated by the kit.
        ServerSettingsLocalization.language = .simplifiedChinese
        defer { ServerSettingsLocalization.language = .english }
        let untranslated = try kitLiterals().filter { english in
            guard let terminal = table[english], terminal != english else { return false }
            return SL(english) != terminal
        }
        XCTAssertEqual(untranslated.sorted(), [], "add these to ServerSettingsStrings+Terminal.swift with the Terminal's wording")
    }

    func testThePagesTheTwoShareHaveTheSameNamesArtAndOrder() {
        let shared: [(ServerSettingsPage, SettingsPage)] = [(.integrations, .integrations), (.schedules, .schedules), (.remoteHosts, .remoteHosts)]
        for (kit, terminal) in shared {
            XCTAssertEqual(kit.title, terminal.title)
            XCTAssertEqual(kit.symbol, terminal.symbol)
            XCTAssertEqual(kit.art, terminal.asset)
        }
        // After Server, which only the server settings have, the pages follow the Terminal's order.
        let terminalOrder = SettingsPage.allCases.map(\.rawValue)
        let kitOrder = ServerSettingsPage.sidebarGroups.joined().filter { $0 != .server }.map(\.rawValue)
        XCTAssertEqual(kitOrder, terminalOrder.filter { kitOrder.contains($0) })
        XCTAssertEqual(ServerSettingsPage.named("feishu"), .integrations, "a page of an earlier version still opens")
        XCTAssertNil(ServerSettingsPage.named("nope"))
    }

    func testTheAgentLogosAreTheTerminals() {
        XCTAssertEqual(SettingsAgentLogos.ids, CodingAgent.allCases.compactMap(\.descriptor.iconGlyphID))
        XCTAssertEqual(SettingsAgentLogos.images.count, SettingsAgentLogos.ids.count, "every logo is read from the Terminal's glyph pack")
        for (id, image) in zip(SettingsAgentLogos.ids, SettingsAgentLogos.images) {
            let terminal = ProgramIconCatalog.definition(id: id).flatMap(ProgramIconCatalog.glyph)
            XCTAssertEqual(image.tiffRepresentation, terminal?.tiffRepresentation, "\(id) is the Terminal's glyph")
        }
    }

    func testTheBotsRequiredScopesAreTheTerminals() {
        XCTAssertEqual(FeishuScopes.required, FeishuSetupPlan.requiredScopes)
        XCTAssertEqual(FeishuScopes.permissionImportJSON, FeishuSetupPlan.permissionImportJSON)
        XCTAssertEqual(FeishuScopes.manageAppURL(domain: "feishu", appID: "cli_1"), FeishuSetupPlan.manageAppURL(domain: .feishu, appID: "cli_1"))
        XCTAssertEqual(FeishuScopes.manageAppURL(domain: "lark", appID: ""), FeishuSetupPlan.manageAppURL(domain: .lark, appID: ""))
    }

    // MARK: What the pages do and refuse

    /// The agents a Feishu session or a scheduled task can start with: same ones, same order.
    @MainActor
    func testTheLauncherAgentsAreTheTerminalsInItsOrder() {
        XCTAssertEqual(FeishuPage.launcherAgents.map(\.id), FeishuLauncherAgent.allCases.map(\.rawValue))
        XCTAssertEqual(FeishuPage.launcherAgents.map(\.label), FeishuLauncherAgent.allCases.map(\.displayName))
    }

    /// A new task starts as the Terminal's editor starts one.
    @MainActor
    func testANewTaskStartsAsTheTerminalsDoes() {
        let terminal = FeishuScheduleFormDraft.newTask(defaultAgent: .claude)
        let kit = ScheduleEditorModel(defaultAgent: "claude")
        XCTAssertEqual(kit.calendarID, terminal.calendarID)
        XCTAssertEqual(kit.calendarDayType, terminal.calendarDayType.rawValue)
        XCTAssertEqual(kit.cron, terminal.triggerExpression)
        XCTAssertEqual(kit.timeZone, terminal.timeZoneIDText)
        XCTAssertEqual(kit.agent, terminal.agent.rawValue)
        XCTAssertEqual(ScheduleEditorModel.newTaskCalendarID, FeishuWorkCalendarRegistry.chinaCalendarID)
    }

    /// The schedule editor's and defaults' checks are copies of the Terminal's (the kit cannot
    /// link its code): the same entries are refused, with the same words.
    @MainActor
    func testScheduleEntriesAreRefusedAsTheTerminalRefusesThem() {
        for zone in ["Asia/Singapore", " Asia/Shanghai ", "UTC", "GMT", "Etc/UTC", "utc", "asia/singapore", "Mars/Olympus", "", "  ",
                     "PST", "EST", "GMT+8", "America/New_York", "system", "Asia/ Shanghai"] {
            XCTAssertEqual(ScheduleValidation.timeZone(zone), FugueScheduleTimeZone.validatedIdentifier(zone), "time zone “\(zone)”")
        }
        XCTAssertEqual(ScheduleValidation.invalidTimeZone("Mars/Olympus"),
                       FeishuScheduleEngine.LocalScheduleError.invalidTimeZone("Mars/Olympus").localizedDescription)

        for chat in ["oc_team", " oc_team ", "oc_", "oc", "team", "", "ou_me", "oc_a b", "oc_\u{4e2d}", "OC_team", "oc_a-b_c9"] {
            XCTAssertEqual(ScheduleValidation.isGroupChatID(chat), FeishuScheduleTarget.isValidGroupChatID(chat), "group “\(chat)”")
        }

        let expressions = [
            "0 9 * * 1-5", " 30 17 * JAN-MAR MON-FRI ", "*/15 * * * *", "0 0 1 1 *", "0 9 * * 7", "0 9 * * 0,6", "5-10/2 * * * *",
            "@daily", "@hourly", "@weekly", "@monthly", "@yearly", "@annually", "@midnight", "@reboot", "@nope",
            "", "   ", "0 9 * *", "0 9 * * * *", "61 9 * * *", "0 24 * * *", "0 9 0 * *", "0 9 32 * *", "0 9 * 13 *", "0 9 * * 8",
            "0 9 * * funday", "*/0 9 * * *", "*/x 9 * * *", "10-5 9 * * *", "a 9 * * *", "1,,2 9 * * *", "1- 9 * * *", "-1 9 * * *",
            "0 9 * jan mon", "0 9 * JAN,MAR,13 *", "0 9 ? * *", "0 9 L * *", "0\t9\t*\t*\t*", "1/5 * * * *", "*/60 * * * *", "0-59/61 * * * *",
        ]
        for expression in expressions {
            var terminal: String?
            do { _ = try FeishuCronExpression(expression) } catch { terminal = error.localizedDescription }
            XCTAssertEqual(ScheduleValidation.cronError(expression), terminal, "cron “\(expression)”")
        }
        for minutes in [-1, 0, 1, 60, 10_080, 10_081, 20_000] {
            var terminal: String?
            do { try FeishuScheduleTrigger.interval(minutes: minutes).validate() } catch { terminal = error.localizedDescription }
            XCTAssertEqual(ScheduleValidation.intervalError(minutes: minutes), terminal, "interval \(minutes)")
        }

        let templates = [
            "{{name}}", "📊 {{name}} {{date}}", "{{name}} {{date+1}} {{date-366}} {{date+367}}", "{{week}} {{week-1}} {{week+53}} {{week+54}}",
            "{{date:yyyy-MM-dd}}", "{{date:}}", "{{date: }}", "{{time}}", "{{time:HH:mm}}", "{{weekday}}", "{{weekday+1}}", "{{month}}", "{{year}}",
            "{{agent}}", "{{run}}", "{{nope}}", "{{ }}", "{{}}", "{{", "a {{name", "a }} b", "}}", "{{name}} }}", "{{name+1}}", "{{name:x}}",
            "{{date+x}}", "{{date+}}", "{{date+1+2}}", "{{ name }}", "{{NAME}}", "{name}", "", "plain title", "{{date:\(String(repeating: "y", count: 129))}}",
            "{{date:yyyy{{name}}}}", "{{week:ww}}", "{{date+1:MM-dd}}", "{{datetime}}", "{{id}}", "{{calendar}}", "{{trigger}}",
            "{{date:+1d}}", "{{date:-366D}}", "{{date:+367d}}", "{{date:+1w}}", "{{date:1d}}", "{{date:+d}}", "{{date:+1.5d}}", "{{date: +2d }}",
            "{{week:+1w}}", "{{week:-53w}}", "{{week:+54w}}", "{{week:+1d}}", "{{week|ww}}", "{{week:+1w|ww}}",
            "{{date|yyyy/MM/dd}}", "{{date:+1d|MM-dd}}", "{{date|}}", "{{date| }}", "{{date|\(String(repeating: "y", count: 128))}}",
            "{{date|\(String(repeating: "y", count: 129))}}", "{{date|a\tb}}", "{{time|HH:mm:ss}}", "{{time:+1d}}", "{{time|}}",
            "{{name|x}}", "{{weekday:x}}", "{{weekday|EEE}}", "{{run:1}}", "{{run|x}}", "{{agent:x}}", "{{agent|x}}", "{{:x}}", "{{|x}}",
            "{{ Date : +1d | yyyy }}", "{{name}}{{run}}{{agent}}{{weekday}}", "{{name}} {{", "{{a}}}", "{{{name}}}", "{ {name} }",
        ]
        for template in templates {
            var terminal: String?
            do { try FeishuScheduleTitleTemplate.validate(template) } catch { terminal = error.localizedDescription }
            XCTAssertEqual(ScheduleValidation.titleTemplateError(template), terminal, "title template “\(template)”")
        }

        XCTAssertEqual(ScheduleValidation.workspaceNameMaxLength, FugueScheduleWorkspaceName.maxLength)
        XCTAssertEqual(ScheduleValidation.workspaceNameMaxScalars, FugueScheduleWorkspaceName.maxScalarCount)
        let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}"
        for name in ["Nightly", "  Nightly  ", "", "   ", String(repeating: "n", count: 60), String(repeating: "n", count: 61), "Night\u{07}ly",
                     "Night\nly", String(repeating: family, count: 19), String(repeating: family, count: 30), "夜间任务"] {
            var terminal: String?
            var refused: FugueScheduleWorkspaceName.ValidationError?
            do { terminal = try FugueScheduleWorkspaceName.validateOptional(name) } catch { refused = error as? FugueScheduleWorkspaceName.ValidationError }
            switch ScheduleValidation.workspaceName(name) {
            case .success(let kit):
                XCTAssertNil(refused, "workspace name “\(name)”")
                XCTAssertEqual(kit, terminal, "workspace name “\(name)”")
            case .failure(let invalid):
                switch refused {
                case .containsControlCharacters: XCTAssertEqual(invalid.message, L("Workspace name cannot contain control characters."))
                case .tooLong(let max): XCTAssertEqual(invalid.message, L(format: "Workspace name must be at most %d characters.", max))
                case nil: XCTFail("the Terminal takes workspace name “\(name)”")
                }
            }
        }
    }

    /// The work calendar's detail line shows when the Terminal shows it.
    @MainActor
    func testTheCalendarsDetailShowsWhenTheTerminalShowsIt() {
        let details = ["", "  ", "CN work calendar already covers through 2026-12-31.", "Coverage through 2027-12-31", "已覆盖至 2026-12-31。",
                       "中国法定工作日历已覆盖至 2026-12-31", "覆盖至 2026-02-30", "Coverage through soon", "The 2026 calendar expires in 20 days.",
                       "Automatic work calendar updates are disabled.", "工作日历自动更新已关闭", "Turned off by policy.", "Updated: 2027",
                       "The source did not answer."]
        let outcomes: [FeishuWorkCalendarAutoUpdateStatus.Outcome] = [.neverChecked, .updated, .upToDate, .notPublished, .disabled, .validationFailed, .failed]
        for outcome in outcomes {
            for detail in details {
                for (updated, pending, coverage) in [([Int](), [Int](), "2026-12-31" as String?), ([2027], [], "2027-12-31"), ([], [2027], nil)] {
                    let terminal = FeishuWorkCalendarAutoUpdateStatus(enabled: true, outcome: outcome, detail: detail, currentCoverageEnd: coverage,
                                                                      updatedYears: updated, pendingYears: pending)
                    var raw: [String: Any] = ["enabled": true, "outcome": outcome.rawValue, "detail": detail,
                                              "updated_years": updated, "pending_years": pending]
                    raw["coverage_end"] = coverage
                    let kit = WorkCalendarAutoUpdateDTO(raw: raw)
                    XCTAssertEqual(kit.detailToDisplay, FeishuScheduleDisplayHelpers.calendarAutoUpdateDetailToDisplay(terminal),
                                   "\(outcome.rawValue) “\(detail)” \(updated) \(pending)")
                    XCTAssertEqual(kit.isError, outcome.isError)
                    XCTAssertEqual(SchedulesPage.outcomeLabel(outcome.rawValue), outcome.localizedLabel)
                }
            }
        }
    }

    /// Add Remote Host reads an address as the Terminal's dialog does, and refuses it in its words.
    @MainActor
    func testAHostAddressIsReadAsTheTerminalReadsIt() {
        let addresses = [
            "", "  ", "my box:14580", "https://devbox.example.com", "https://devbox.example.com:8443/", "http://10.0.0.2:14580",
            "HTTP://Devbox.Example.com:80/path?x=1#frag", "ws://10.0.0.2:14580", "wss://devbox.example.com/v1/ws", "WSS://devbox.example.com",
            "https://relay.example.com/t/linux-9f8e", "https://relay.example.com/t/linux-9f8e/mobile?token=abc",
            "https://relay.example.com/prefix/t/linux-9f8e/v1/ws", "https://relay.example.com/t/short", "https://relay.example.com/docs/t/",
            "https://relay.example.com/t/bad*tunnel", "http://10.0.0.2:14580/mobile?token=tok&x=1", "https://", "http://:80", "https://[::1]:14580",
            "ssh://me@build.local", "ssh://me@build.local:2222", "ssh://build.local", "SSH://me@build.local", "me@build.local", "me@build.local:2222",
            "ssh://", "@", "me@", "devbox.local:14580", "10.0.0.2:14580", "devbox", "devbox:0", "devbox:99999", "devbox:port", ":14580",
            "ftp://devbox", "unix:/tmp/fugue/server.sock", "/tmp/fugue/server.sock", "/tmp/custom.sock", "/", "~/fugue/server.sock", "~fugue",
            "ssh me@build.local", "[::1]:14580",
        ]
        for address in addresses {
            switch (RemoteHostAddress.parse(address), ParsedRemoteHostAddress.parse(address)) {
            case (.success(let kit), .success(let terminal)):
                XCTAssertEqual(kit.kind, terminal.kind.rawValue, address)
                XCTAssertEqual(kit.normalized, terminal.normalizedAddress, address)
                XCTAssertEqual(kit.displayHost, terminal.displayHost, address)
                XCTAssertEqual(kit.token, terminal.extractedToken, address)
                XCTAssertEqual(kit.relayTunnelID, terminal.relayTunnelID, address)
            case (.failure(let kit), .failure(let terminal)):
                XCTAssertEqual(kit.localizedDescription, terminal.localizedDescription, address)
            case (.success, .failure(let terminal)):
                XCTFail("“\(address)”: the Terminal refuses it (\(terminal.localizedDescription))")
            case (.failure(let kit), .success):
                XCTFail("“\(address)”: the Terminal takes it, the server settings say \(kit.localizedDescription)")
            }
        }
    }

    /// A result of the Terminal's Settings search on a shared page has the same id as the shared
    /// page's own search, names the same section or row of the page and reads the same; none is
    /// missing from the shared search but the Terminal's own cards in the pages' slots, and the
    /// shared search lists nothing more on those pages but its own.
    @MainActor
    func testSharedSearchResultsLandWhereTheTerminalsDo() {
        let shared: [SettingsPage: ServerSettingsPage] = [.integrations: .integrations, .schedules: .schedules, .remoteHosts: .remoteHosts]
        // The Terminal's own cards, drawn in the shared pages' slots (`ServerSettingsHosting`):
        // Fugue Agents and the menu bar helper do not show them, so their search does not list them.
        let terminalOnly: [String: String] = [
            "session-clear-tab-naming": "Reset tab name on new session, a setting of the Terminal's tabs (`codingAgentsAccessory`)",
            "feishu-topic-routing": "Topic Routing, the routes of the Terminal's own Feishu bridge (`feishuAccessory`)",
        ]
        let onSharedPages = SettingsSearchEntry.all.filter { shared[$0.page] != nil }
        XCTAssertEqual(onSharedPages.map(\.id).filter { terminalOnly[$0] != nil }.sorted(), terminalOnly.keys.sorted(),
                       "`terminalOnly` lists a result the Terminal's search no longer has")
        for id in terminalOnly.keys {
            XCTAssertNil(ServerSettingsSearchEntry.all.first { $0.id == id }, "\(id) is the Terminal's own: the shared search does not list it")
        }
        let terminalEntries = onSharedPages.filter { terminalOnly[$0.id] == nil }
        var compared = 0
        for terminal in terminalEntries {
            guard let kit = ServerSettingsSearchEntry.all.first(where: { $0.id == terminal.id }) else {
                XCTFail("the server settings' search has no “\(terminal.id)” (\(terminal.title))")
                continue
            }
            compared += 1
            // A page opened from another (Agent Commands) is found under the one in the sidebar.
            XCTAssertEqual(kit.page.sidebarPage, shared[terminal.page], terminal.id)
            XCTAssertEqual(kit.target, terminal.target, "\(terminal.id) scrolls to the same section")
            XCTAssertEqual(kit.title, terminal.title, terminal.id)
            XCTAssertEqual(kit.section, terminal.section, terminal.id)
            XCTAssertEqual(kit.detail, terminal.detail, terminal.id)
        }
        XCTAssertEqual(compared, terminalEntries.count, "every result of a shared page was compared")
        XCTAssertGreaterThan(compared, 15)

        // The other way round: a result the Terminal dropped (a setting that is fixed now) is not
        // left in the server settings' search. These are the server settings' own.
        let kitOnly: [String: String] = [
            "feishu-permissions": "the Terminal finds Bot Permissions through its Feishu entry's keywords",
            "feishu-grants": "as above, Collaborator Grants",
            "feishu-server-only": "the card of settings the Terminal's page has no row for (`FeishuServerOnlyCard`)",
        ]
        XCTAssertEqual(terminalEntries.first { $0.id == "feishu-personal-trigger" }?.target, "feishu-bridge")
        let terminalIDs = Set(terminalEntries.map(\.id))
        let extra = ServerSettingsSearchEntry.all.filter { shared.values.contains($0.page) && !terminalIDs.contains($0.id) }.map(\.id)
        XCTAssertEqual(extra.sorted(), kitOnly.keys.sorted(),
                       "the server settings' search has results on shared pages that the Terminal's has not: drop them, or list them in `kitOnly`")

        // The rows inside Feishu's Advanced are found by the same words, "advanced" included.
        for id in ["feishu-target-chat-id", "feishu-card-footer-extension"] {
            XCTAssertEqual(ServerSettingsSearchEntry.all.first { $0.id == id }?.target, id, "\(id) is its row's own id")
        }
        for query in ["advanced", "高级"] {
            let terminal = terminalEntries.filter { $0.keywords.localizedCaseInsensitiveContains(query) }.map(\.id)
            XCTAssertEqual(terminal.sorted(), ["feishu-card-footer-extension", "feishu-target-chat-id"], query)
            XCTAssertEqual(ServerSettingsSearchEntry.matches(query).map(\.id).sorted(), terminal.sorted(),
                           "“\(query)” finds what the Terminal's search finds on the shared pages")
        }
        // The Terminal's search sends these two to rows inside Advanced, which the page opens for them.
        let advanced = Set(terminalEntries.filter { ["feishu-target-chat-id", "feishu-card-footer-extension"].contains($0.id) }.compactMap(\.target))
        XCTAssertEqual(advanced, FeishuPage.advancedRowIDs)
        XCTAssertEqual(advanced, [FeishuPage.targetChatRowID, FeishuPage.cardFooterScriptRowID])
    }
}
