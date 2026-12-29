import Foundation
import XCTest
@testable import FugueServerSettingsKit

/// What the server settings say and refuse where the Terminal's Settings pages say and refuse
/// it: the Feishu card's lines after an action, the schedule editor's and defaults' checks, the
/// work calendar's detail, the Add Remote Host dialog's reading of an address, and where a search
/// result lands. `ServerSettingsDriftTests` (FugueTests) holds the same against the Terminal's code.
@MainActor
final class ServerSettingsTerminalBehaviourTests: XCTestCase {
    override func tearDown() {
        ServerSettingsLocalization.language = .english
        super.tearDown()
    }

    // MARK: Feishu

    func testTheFeishuCardSaysWhatAnActionDid() {
        XCTAssertEqual(FeishuPage.connectedNote(target: " "),
                       "Bot connected! Send a direct message to it in Feishu, then confirm the pairing request on this Mac.")
        XCTAssertEqual(FeishuPage.connectedNote(target: "ou_me"), "Bot connected and ready.")
        XCTAssertEqual(FeishuPage.targetNote("  "),
                       "Cleared target conversation. Send a direct message to the bot in Feishu to pair automatically.")
        XCTAssertEqual(FeishuPage.targetNote("ou_me"), "Switched target to Direct Message.")
        XCTAssertEqual(FeishuPage.targetNote(" oc_team "), "Switched target Chat ID to oc_team.")

        ServerSettingsLocalization.language = .simplifiedChinese
        XCTAssertEqual(FeishuPage.connectedNote(target: "ou_me"), "机器人已连接就绪。")
        XCTAssertEqual(FeishuPage.targetNote("oc_team"), "已将目标 Chat ID 修改为 oc_team。")
        XCTAssertEqual(SL("Personal bot created and connected automatically."), "个人专属机器人已创建并自动完成连接。")
    }

    func testAgentsAreOfferedInTheTerminalsOrder() {
        XCTAssertEqual(FeishuPage.launcherAgents.map(\.id), ["codex", "traex", "claude", "antigravity", "cursor"])
    }

    func testTheFooterRefreshIsKeptBetweenTenSecondsAndAnHour() {
        XCTAssertEqual(FeishuCardFooterScriptRow.refreshSeconds("5"), 10)
        XCTAssertEqual(FeishuCardFooterScriptRow.refreshSeconds(" 45 "), 45)
        XCTAssertEqual(FeishuCardFooterScriptRow.refreshSeconds("86400"), 3_600)
        XCTAssertEqual(FeishuCardFooterScriptRow.refreshSeconds("-3"), 10)
        XCTAssertEqual(FeishuCardFooterScriptRow.refreshSeconds("soon"), 60, "not a number: the default")
        XCTAssertEqual(FeishuCardFooterScriptRow.refreshSeconds(""), 60)
    }

    func testALarkTenantIsSaidOnceWhileTheCodeWaits() {
        var lark = FeishuLarkSwitch()
        XCTAssertNil(lark.hint(status: "pending", brand: nil))
        XCTAssertNil(lark.hint(status: "pending", brand: "feishu"))
        XCTAssertNil(lark.hint(status: "completed", brand: "lark"), "nothing to wait for any more")
        XCTAssertEqual(lark.hint(status: "pending", brand: "Lark"), "Switched to Lark international domain…")
        XCTAssertNil(lark.hint(status: "pending", brand: "lark"), "said once")

        var quiet = FeishuLarkSwitch()
        XCTAssertNil(quiet.hint(status: "slow_down", brand: "lark"), "a slow_down answer moves on without a word")
        XCTAssertTrue(quiet.switched)
        XCTAssertNil(quiet.hint(status: "pending", brand: "lark"))
    }

    func testARegistrationPollSaysTheTenantsBrand() async throws {
        let (store, transport) = SettingsFixtures.store()
        transport.replies["feishu.registration.poll"] = ["status": "pending", "tenant_brand": "lark"]
        let reply = try await store.pollFeishuRegistration(id: "r1")
        XCTAssertEqual(reply.status, "pending")
        XCTAssertEqual(reply.brand, "lark")
        transport.replies["feishu.registration.poll"] = ["status": "pending"]
        let plain = try await store.pollFeishuRegistration(id: "r1")
        XCTAssertNil(plain.brand)
    }

    // MARK: Scheduled tasks

    func testANewTaskFollowsTheChinaWorkCalendar() async throws {
        let model = ScheduleEditorModel(defaultAgent: "claude")
        XCTAssertEqual(model.calendarID, "cn")
        model.name = "Brief"
        model.prompt = "Summarise"
        XCTAssertNil(model.validationError)
        XCTAssertEqual(model.fields["calendarID"] as? String, "cn")

        // A task saved without a calendar keeps none.
        let (store, _) = SettingsFixtures.store()
        await store.start()
        let saved = try XCTUnwrap(store.schedules?.tasks.first { $0.id == "t2" })
        XCTAssertNil(saved.calendarID)
        XCTAssertEqual(ScheduleEditorModel(task: saved).calendarID, "")
        store.stop()
    }

    func testTheCalendarsLastCheckThatFailedIsCalledCheckFailed() {
        XCTAssertEqual(SchedulesPage.outcomeLabel("failed"), "Check failed")
        ServerSettingsLocalization.language = .simplifiedChinese
        XCTAssertEqual(SchedulesPage.outcomeLabel("failed"), "检查失败")
    }

    func testTheCalendarsDetailShowsWhenItSaysMoreThanTheSummary() {
        func status(_ outcome: String, _ detail: String, updated: [Int] = [], pending: [Int] = [], coverage: String? = "2026-12-31")
            -> WorkCalendarAutoUpdateDTO {
            var raw: [String: Any] = ["enabled": true, "outcome": outcome, "detail": detail, "updated_years": updated, "pending_years": pending]
            raw["coverage_end"] = coverage
            return WorkCalendarAutoUpdateDTO(raw: raw)
        }
        XCTAssertEqual(status("updated", "Updated: 2027", updated: [2027]).updatedYears, [2027])
        XCTAssertEqual(status("not_published", "", pending: [2027]).pendingYears, [2027])

        XCTAssertNil(status("up_to_date", "  ").detailToDisplay)
        XCTAssertNil(status("up_to_date", "CN work calendar already covers through 2026-12-31.").detailToDisplay, "repeats the summary")
        XCTAssertNil(status("up_to_date", "已覆盖至 2026-12-31。").detailToDisplay)
        XCTAssertNil(status("never_checked", "Coverage through 2027-12-31", coverage: nil).detailToDisplay, "any date is the coverage")
        XCTAssertEqual(status("up_to_date", "Coverage through 2026-02-30").detailToDisplay, "Coverage through 2026-02-30", "no such day")
        XCTAssertEqual(status("up_to_date", "The 2026 calendar expires in 20 days.").detailToDisplay, "The 2026 calendar expires in 20 days.")
        XCTAssertEqual(status("updated", " Updated: 2027 ", updated: [2027]).detailToDisplay, "Updated: 2027")
        XCTAssertEqual(status("not_published", "2027 is not published yet.").detailToDisplay, "2027 is not published yet.")
        XCTAssertEqual(status("up_to_date", "Coverage through 2026-12-31", pending: [2027]).detailToDisplay, "Coverage through 2026-12-31",
                       "years still to come: the detail stays")
        XCTAssertNil(status("disabled", "Automatic work calendar updates are disabled.").detailToDisplay)
        XCTAssertNil(status("disabled", "工作日历自动更新已关闭").detailToDisplay)
        XCTAssertEqual(status("disabled", "Turned off by policy.").detailToDisplay, "Turned off by policy.")

        let failed = status("failed", "The source did not answer.")
        XCTAssertTrue(failed.isError)
        XCTAssertEqual(failed.detailToDisplay, "The source did not answer.")
        XCTAssertTrue(status("validation_failed", "x").isError)
        XCTAssertFalse(status("updated", "x").isError)
    }

    func testTheEditorRefusesWhatTheTerminalsRefuses() {
        func model(_ change: (ScheduleEditorModel) -> Void) -> ScheduleEditorModel {
            let model = ScheduleEditorModel(defaultAgent: "claude")
            model.name = "Brief"
            model.prompt = "Summarise"
            change(model)
            return model
        }
        XCTAssertNil(model { _ in }.validationError)

        // The trigger.
        XCTAssertEqual(model { $0.cron = "0 9 * *" }.validationError,
                       "Cron expression must have 5 fields (minute hour day month weekday); found 4.")
        XCTAssertEqual(model { $0.cron = "61 9 * * *" }.validationError, "Cron minute value 61 is out of range (0–59).")
        XCTAssertEqual(model { $0.cron = "0 9 * * funday" }.validationError, "Invalid cron day-of-week field: 'funday'.")
        XCTAssertEqual(model { $0.cron = "*/0 9 * * *" }.validationError, "Invalid cron minute step: '*/0'.")
        XCTAssertNil(model { $0.cron = "@daily" }.validationError)
        XCTAssertNil(model { $0.cron = " 30 17 * JAN-MAR MON-FRI " }.validationError)
        XCTAssertEqual(model { $0.timeZone = "Mars/Olympus" }.validationError,
                       "Invalid time zone 'Mars/Olympus'. Use a valid IANA time zone (e.g. Asia/Singapore).")
        XCTAssertNil(model { $0.timeZone = " Asia/Singapore " }.validationError)
        XCTAssertEqual(model { $0.triggerKind = .interval; $0.intervalText = "0" }.validationError,
                       "Interval must be a positive integer number of minutes.")
        XCTAssertEqual(model { $0.triggerKind = .interval; $0.intervalText = "20000" }.validationError,
                       "Cron interval value 20000 is out of range (1–10080).")
        XCTAssertNil(model { $0.triggerKind = .interval; $0.intervalText = "10080" }.validationError)
        // A time zone left in the field counts only for a cron trigger.
        XCTAssertNil(model { $0.triggerKind = .interval; $0.timeZone = "Mars/Olympus" }.validationError)

        // The precondition: switched on, it needs a script.
        XCTAssertEqual(model { $0.preconditionEnabled = true; $0.preconditionScript = " \n" }.validationError,
                       "Precondition script cannot be empty.")
        XCTAssertNil(model { $0.preconditionEnabled = true; $0.preconditionScript = "exit 0" }.validationError)
        XCTAssertNil(model { $0.preconditionEnabled = false; $0.preconditionScript = "" }.validationError)

        // The idle hours: said, not dropped or pulled up to zero.
        let idle = "Tab idle close hours must be a non-negative number (0 disables auto-close)."
        XCTAssertEqual(model { $0.tabIdleCloseHours = "soon" }.validationError, idle)
        XCTAssertEqual(model { $0.tabIdleCloseHours = "-2" }.validationError, idle)
        XCTAssertEqual(model { $0.tabIdleCloseHours = "inf" }.validationError, idle)
        XCTAssertNil(model { $0.tabIdleCloseHours = " 0 " }.validationError)
        XCTAssertNil(model { $0.tabIdleCloseHours = "1.5" }.validationError)
        XCTAssertNil(model { $0.notifyOnly = true; $0.tabIdleCloseHours = "soon" }.validationError, "a notification opens no tab")

        // The group and the title template.
        XCTAssertEqual(model { $0.targetMode = .group; $0.targetGroupChatID = "oc_" }.validationError,
                       "Group target chat ID must start with oc_: oc_")
        XCTAssertEqual(model { $0.targetMode = .group; $0.targetGroupChatID = "oc_a b" }.validationError,
                       "Group target chat ID must start with oc_: oc_a b")
        XCTAssertNil(model { $0.targetMode = .group; $0.targetGroupChatID = "oc_team" }.validationError)
        XCTAssertEqual(model { $0.titleTemplate = "{{name}} {{nope}}" }.validationError,
                       "Unknown variable in title template placeholder: {{nope}}")
        XCTAssertNil(model { $0.titleTemplate = "📊 {{name}} {{date}}" }.validationError)

        // In the Terminal's order: the form's checks, then the prompt, the group, the template.
        let several = model {
            $0.cron = "nope"
            $0.preconditionEnabled = true
            $0.tabIdleCloseHours = "x"
            $0.prompt = ""
            $0.targetMode = .group
            $0.titleTemplate = "{{"
        }
        XCTAssertEqual(several.validationError, "Cron expression must have 5 fields (minute hour day month weekday); found 1.")
        several.cron = "0 9 * * *"
        XCTAssertEqual(several.validationError, "Precondition script cannot be empty.")
        several.preconditionEnabled = false
        XCTAssertEqual(several.validationError, "Tab idle close hours must be a non-negative number (0 disables auto-close).")
        several.tabIdleCloseHours = ""
        XCTAssertEqual(several.validationError, "Schedule prompt cannot be empty.")
        several.prompt = "Summarise"
        XCTAssertEqual(several.validationError, "Group target chat ID must start with oc_: ")
        several.targetGroupChatID = "oc_team"
        XCTAssertEqual(several.validationError, "Title template has an unclosed placeholder: {{")
    }

    func testTheValidatorsSayWhatIsWrongInTheSettingsLanguage() {
        XCTAssertEqual(ScheduleValidation.timeZone(" Asia/Singapore "), "Asia/Singapore")
        XCTAssertEqual(ScheduleValidation.timeZone("UTC"), "UTC")
        XCTAssertNil(ScheduleValidation.timeZone("Mars/Olympus"))
        XCTAssertNil(ScheduleValidation.timeZone(""))
        XCTAssertTrue(ScheduleValidation.isGroupChatID(" oc_team "))
        XCTAssertFalse(ScheduleValidation.isGroupChatID("oc_"))
        XCTAssertFalse(ScheduleValidation.isGroupChatID("team"))

        XCTAssertNil(ScheduleValidation.titleTemplateError("{{name}} {{date:+1d}} {{week:-1w}} {{date|yyyy/MM/dd}} {{time|HH:mm}} {{Run}}"))
        XCTAssertEqual(ScheduleValidation.titleTemplateError("a }} b"), "Title template has an unmatched closing delimiter: }}")
        XCTAssertEqual(ScheduleValidation.titleTemplateError("{{ }}"), "Title template contains an empty placeholder: {{ }}")
        XCTAssertEqual(ScheduleValidation.titleTemplateError("{{date:+999d}}"),
                       "Offset out of range (max ±366) in title template placeholder: {{date:+999d}}")
        XCTAssertEqual(ScheduleValidation.titleTemplateError("{{date:tomorrow}}"), "Invalid offset in title template placeholder: {{date:tomorrow}}")
        XCTAssertEqual(ScheduleValidation.titleTemplateError("{{name:x}}"), "Unsupported argument in title template placeholder: {{name:x}}")
        XCTAssertEqual(ScheduleValidation.titleTemplateError("{{week|ww}}"), "Unsupported format in title template placeholder: {{week|ww}}")
        XCTAssertEqual(ScheduleValidation.titleTemplateError("{{date| }}"), "Empty format in title template placeholder: {{date| }}")

        ServerSettingsLocalization.language = .simplifiedChinese
        XCTAssertEqual(ScheduleValidation.titleTemplateError("{{nope}}"), "标题模板占位符包含未知变量：{{nope}}")
        XCTAssertEqual(ScheduleValidation.titleTemplateError("{{date:+999d}}"), "标题模板占位符偏移量超出范围（最大 ±366）：{{date:+999d}}")
        XCTAssertEqual(SL("Precondition script cannot be empty."), "前置条件脚本不能为空。")
    }

    func testTheDefaultsRefuseABadTemplateAndAWorkspaceNameThatIsTooLong() throws {
        let saved = ScheduleDefaultsDraft(schedule: ["default_target": "direct", "tab_idle_close_hours": 12, "max_run_hours": 4,
                                                     "failure_alert_threshold": 3])
        func result(_ change: (inout ScheduleDefaultsDraft) -> Void) -> Result<[String: Any], ScheduleDefaultsDraft.Invalid> {
            var draft = saved
            change(&draft)
            return draft.patch()
        }
        func message(_ change: (inout ScheduleDefaultsDraft) -> Void) -> String? {
            if case .failure(let invalid) = result(change) { return invalid.message }
            return nil
        }
        XCTAssertEqual(message { $0.titleTemplate = "{{name}} {{nope}}" }, "Unknown variable in title template placeholder: {{nope}}")
        XCTAssertEqual(message { $0.targetIsGroup = true; $0.targetGroupChatID = "oc_" }, "Group target chat ID must start with oc_: oc_")
        XCTAssertEqual(message { $0.timeZone = "Mars/Olympus" },
                       "Invalid time zone 'Mars/Olympus'. Use a valid IANA time zone (e.g. Asia/Singapore).")

        // 60 characters fit; one more is refused, never cut.
        let fits = String(repeating: "n", count: 60)
        XCTAssertEqual(try result { $0.workspaceName = " \(fits) " }.get()["workspace_name"] as? String, fits)
        XCTAssertEqual(message { $0.workspaceName = fits + "n" }, "Workspace name must be at most 60 characters.")
        XCTAssertEqual(message { $0.workspaceName = "Night\u{07}ly" }, "Workspace name cannot contain control characters.")
        XCTAssertEqual(try result { $0.workspaceName = "  " }.get()["workspace_name"] as? String, "Scheduled Tasks", "blank: the default name")
        XCTAssertEqual(try result { $0.timeZone = " Asia/Singapore " }.get()["default_time_zone"] as? String, "Asia/Singapore")

        ServerSettingsLocalization.language = .simplifiedChinese
        XCTAssertEqual(message { $0.workspaceName = fits + "n" }, "工作区名称不能超过 60 个字符。")
    }

    func testATasksRunsAreReadAgainWhileTheirSheetIsOpen() async throws {
        let (store, transport) = SettingsFixtures.store()
        await store.start()
        var reads = 0
        let following = Task { @MainActor in
            await ScheduleRunsSheet.follow(every: 0.05) {
                if await store.readScheduledTaskRuns(id: "t1", limit: 30) != nil { reads += 1 }
            }
        }
        try await waitUntil("the runs are read again") { reads >= 3 }
        following.cancel()
        await following.value
        let stopped = reads
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(reads, stopped, "closing the sheet ends the reading")
        XCTAssertGreaterThan(ScheduleRunsSheet.defaultRefreshInterval, 1, "a modest pace")

        // A read the server does not answer leaves the list as it is.
        transport.replies["feishu.schedule.cli/schedule.runs"] = nil
        transport.replies["feishu.schedule.cli"] = nil
        let unanswered = await store.readScheduledTaskRuns(id: "t1", limit: 30)
        XCTAssertNil(unanswered)
        store.stop()
    }

    // MARK: Remote hosts

    func testAnAddressIsReadAsTheTerminalsDialogReadsIt() throws {
        func parsed(_ raw: String) throws -> RemoteHostAddress { try RemoteHostAddress.parse(raw).get() }
        func refusal(_ raw: String) -> String? {
            if case .failure(let error) = RemoteHostAddress.parse(raw) { return error.localizedDescription }
            return nil
        }
        XCTAssertEqual(try parsed("https://devbox.example.com:8443").kind, "https")
        XCTAssertEqual(try parsed("ws://10.0.0.2:14580").kind, "http")
        XCTAssertEqual(try parsed("ws://10.0.0.2:14580").normalized, "http://10.0.0.2:14580")
        XCTAssertEqual(try parsed("WSS://devbox.example.com/v1/ws").normalized, "https://devbox.example.com")
        XCTAssertEqual(try parsed("devbox.local:14580").kind, "http")
        XCTAssertEqual(try parsed("devbox.local:14580").normalized, "http://devbox.local:14580")
        XCTAssertEqual(try parsed("me@build.local").normalized, "ssh://me@build.local")
        XCTAssertEqual(try parsed("ssh://me@build.local:2222").normalized, "ssh://me@build.local:2222")
        XCTAssertEqual(try parsed("/tmp/fugue/server.sock").kind, "unixSocket")
        XCTAssertEqual(try parsed("/tmp/fugue/server.sock").displayHost, "fugue")

        let relayed = try parsed("https://relay.example.com/t/linux-9f8e/mobile?token=abc")
        XCTAssertEqual(relayed.normalized, "https://relay.example.com/t/linux-9f8e")
        XCTAssertEqual(relayed.relayTunnelID, "linux-9f8e")
        XCTAssertEqual(relayed.token, "abc")
        XCTAssertTrue(relayed.isRelayed)
        XCTAssertFalse(try parsed("https://example.com/t/short").isRelayed, "a tunnel id has 8 characters or more")
        XCTAssertFalse(try parsed("https://example.com/docs/t").isRelayed)

        XCTAssertEqual(refusal("  "), "Enter a server’s address, an ssh:// login, or a socket path.")
        XCTAssertEqual(refusal("my box:14580"), "Host address cannot contain spaces.")
        XCTAssertEqual(refusal("https://"),
                       "Enter an HTTP or HTTPS URL, an ssh:// address, a bare hostname and port, or an absolute socket path.")
        XCTAssertEqual(refusal("ssh://"), "Enter a valid SSH address, such as ssh://user@host.")
        XCTAssertEqual(refusal("devbox"), "“devbox” is not an HTTP, HTTPS, or ssh:// address or an absolute socket path")
        XCTAssertEqual(refusal("devbox:99999"), "“devbox:99999” is not an HTTP, HTTPS, or ssh:// address or an absolute socket path")
        XCTAssertEqual(refusal("ftp://devbox"), "“ftp://devbox” is not an HTTP, HTTPS, or ssh:// address or an absolute socket path")

        ServerSettingsLocalization.language = .simplifiedChinese
        XCTAssertEqual(refusal("my box"), "主机地址不能包含空格。")
        XCTAssertEqual(refusal("devbox"), "“devbox”不是有效的 HTTP、HTTPS、ssh:// 地址或绝对 socket 路径")
    }

    func testTheDialogAsksForATokenWhereverTheAddressIsAWebOne() {
        let model = HostEditorModel()
        XCTAssertNil(model.kind)
        for (address, kind) in [("ws://10.0.0.2:14580", "http"), ("wss://devbox.example.com", "https"), ("devbox.local:14580", "http")] {
            model.address = address
            XCTAssertEqual(model.kind, kind, address)
            XCTAssertTrue(model.needsTokenField, address)
            XCTAssertTrue(model.tokenRequired, address)
            XCTAssertTrue(model.submitDisabled, "\(address): Connect waits for the token")
            XCTAssertNil(model.addressError)
        }
        model.address = "devbox"
        XCTAssertNil(model.kind, "no host yet")
        XCTAssertFalse(model.tokenRequired)
        XCTAssertEqual(model.addressError, "“devbox” is not an HTTP, HTTPS, or ssh:// address or an absolute socket path")
        model.address = "https://relay.example.com/docs/t/"
        XCTAssertFalse(model.isRelayed, "a path with /t/ in it is not a tunnel by that alone")
        model.address = "https://relay.example.com/t/linux-9f8e"
        XCTAssertTrue(model.isRelayed)

        // A discovered machine is the same host however its address is written.
        let open = HostEditorModel(address: "ws://10.0.0.2:14580", choices: [.init(title: "Direct", address: "http://10.0.0.2:14580")],
                                   authRequired: false)
        XCTAssertFalse(open.tokenRequired)
    }

    func testAQRCodeSaysWhetherTheTokenIsStillToType() {
        let model = HostEditorModel()
        XCTAssertFalse(model.importQR(nil))
        XCTAssertFalse(model.importQR([]))
        XCTAssertFalse(model.importQR(["https://relay.example.com/t/linux-9f8e/mobile?token=abc"]), "the code brought its token")
        XCTAssertTrue(model.importQR(["http://10.0.0.2:14580"]), "the token field is next")
    }

    func testTheDeployCommandNamesThePortAndTheRepository() {
        XCTAssertEqual(RelayAddress.deployCommand(port: 9000, repoURL: nil),
                       "git archive --remote=<fugue-repo-url> main relay/deploy.sh | tar -xO | bash -s -- --port 9000")
        XCTAssertEqual(RelayAddress.deployCommand(port: 9000, repoURL: " git@example.com:team/fugue.git \n"),
                       "git archive --remote=git@example.com:team/fugue.git main relay/deploy.sh | tar -xO | bash -s -- --port 9000")
        XCTAssertTrue(RelayAddress.deployCommand(port: 0, repoURL: "").hasSuffix("--port \(RelayAddress.defaultPort)"))
        XCTAssertTrue(RelayAddress.deployCommand(port: 70_000, repoURL: nil).hasSuffix("--port \(RelayAddress.defaultPort)"))
        XCTAssertTrue(RelayAddress.deployCommand(port: 65_535, repoURL: nil).hasSuffix("--port 65535"))
    }

    // MARK: Search

    /// Every search result lands on an id its page's source gives a view, so choosing it scrolls.
    func testEverySearchTargetIsAnIdOfItsPage() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/FugueServerSettingsKit/UI")
        var ids = Set<String>()
        // `.id("web-shell")`, or `.id(Self.targetChatRowID)` with `static let targetChatRowID = "…"`
        // in the same file (the rows inside Feishu's Advanced).
        let pattern = try NSRegularExpression(pattern: "\\.id\\(\"([a-z0-9-]+)\"\\)")
        let named = try NSRegularExpression(pattern: "\\.id\\(Self\\.([A-Za-z0-9]+)\\)")
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8) as NSString
            for match in pattern.matches(in: text as String, range: NSRange(location: 0, length: text.length)) {
                ids.insert(text.substring(with: match.range(at: 1)))
            }
            for match in named.matches(in: text as String, range: NSRange(location: 0, length: text.length)) {
                let name = text.substring(with: match.range(at: 1))
                let constant = try NSRegularExpression(pattern: "static let \(name) = \"([a-z0-9-]+)\"")
                let value = try XCTUnwrap(constant.firstMatch(in: text as String, range: NSRange(location: 0, length: text.length)),
                                          "\(file.lastPathComponent) gives a view the id \(name) and does not say what it is")
                ids.insert(text.substring(with: value.range(at: 1)))
            }
        }
        XCTAssertTrue(ids.isSuperset(of: FeishuPage.advancedRowIDs), "the rows inside Advanced have their ids")
        let targets = Set(ServerSettingsSearchEntry.all.compactMap(\.target))
        XCTAssertEqual(targets.subtracting(ids).sorted(), [], "no view has these ids: the result would open its page unscrolled")
        XCTAssertEqual(Set(ServerSettingsSearchEntry.all.map(\.id)).count, ServerSettingsSearchEntry.all.count, "ids are unique")

        func target(_ id: String) -> String? { ServerSettingsSearchEntry.all.first { $0.id == id }?.target }
        XCTAssertEqual(target("session-naming"), "session-naming")
        XCTAssertEqual(target("feishu-scheduled-tasks"), "feishu-scheduled-tasks")
        XCTAssertEqual(ServerSettingsSearchEntry.all.first { $0.page == .remoteHosts }?.target, "remote-hosts")
        XCTAssertTrue(ServerSettingsSearchEntry.all.filter { $0.page == .remoteHosts }.allSatisfy { $0.target != nil },
                      "Remote Hosts scrolls to its results too")
    }
}
