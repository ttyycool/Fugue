import Foundation
import XCTest
@testable import FugueServerSettingsKit
import FugueTestDefaults

/// What the server settings gained when their pages were laid out as the Terminal's: the page
/// list, the Feishu section's status and target, the scheduled tasks' defaults draft, editor and
/// run history, and the Add Remote Host dialog's rules.
@MainActor
final class ServerSettingsAlignmentTests: XCTestCase {
    override func tearDown() {
        ServerSettingsLocalization.language = .english
        super.tearDown()
    }

    // MARK: Pages

    func testThePagesAreTheTerminalsAndEarlierNamesStillOpen() {
        XCTAssertEqual(ServerSettingsPage.sidebarGroups, [[.server], [.integrations, .schedules, .remoteHosts]])
        XCTAssertEqual(ServerSettingsPage.allCases.map(\.title), ["Server", "Integrations", "Agent Commands", "Scheduled Tasks", "Remote Hosts"])
        XCTAssertEqual(ServerSettingsPage.named("schedules"), .schedules)
        // Web Shell, Feishu and Coding Agents were pages of their own; they are sections of Integrations.
        for (name, target) in ["webShell": "web-shell", "feishu": "feishu-bridge", "agents": "coding-agents"] {
            XCTAssertEqual(ServerSettingsPage.named(name), .integrations)
            XCTAssertEqual(ServerSettingsPage.legacyTargets[name], target)
        }
        XCTAssertNil(ServerSettingsPage.named("relay"))

        let navigation = ServerSettingsNavigation()
        navigation.show(.integrations, target: "feishu-bridge")
        XCTAssertEqual(navigation.page, .integrations)
        XCTAssertEqual(navigation.route.focusTarget, "feishu-bridge")
    }

    func testASearchResultOpensItsSectionOfThePage() throws {
        let entries = ServerSettingsSearchEntry.all
        let bot = try XCTUnwrap(entries.first { $0.id == "feishu-dual-track" })
        XCTAssertEqual(bot.page, .integrations)
        XCTAssertEqual(bot.target, "feishu-bridge")
        // The rows folded under Feishu's Advanced are their own targets (`FeishuAdvancedTests`).
        XCTAssertEqual(entries.first { $0.id == "feishu-target-chat-id" }?.target, FeishuPage.targetChatRowID)
        XCTAssertEqual(entries.first { $0.id == "feishu-card-footer-extension" }?.target, FeishuPage.cardFooterScriptRowID)
        XCTAssertEqual(entries.first { $0.id == "remote-hosts-relay" }?.target, "remote-hosts-relay")
        XCTAssertEqual(Set(entries.map(\.id)).count, entries.count, "ids are unique")
    }

    // MARK: Feishu

    func testTheBotsStateIsWordedAsTheTerminalWordsIt() {
        func config(_ raw: [String: Any]) -> FeishuConfigDocument { FeishuConfigDocument(raw: raw) }
        func status(_ state: String) -> FeishuStatusDTO {
            var status = FeishuStatusDTO()
            status.connection_state = state
            return status
        }
        let bot: [String: Any] = ["app_id": "cli_a", "app_secret": "s", "enabled": true]
        XCTAssertEqual(FeishuPage.statusText(config: config([:]), status: nil), "Not connected")
        XCTAssertEqual(FeishuPage.statusText(config: config(bot.merging(["enabled": false]) { $1 }), status: status("connected")), "Paused")
        XCTAssertEqual(FeishuPage.statusText(config: config(bot), status: status("connected")), "Waiting to pair")
        XCTAssertEqual(FeishuPage.statusText(config: config(bot.merging(["receive_id": "oc_1"]) { $1 }), status: status("connected")), "Connected")
        XCTAssertEqual(FeishuPage.statusText(config: config(bot), status: status("reconnecting(2)")), "Reconnecting…")
        XCTAssertEqual(FeishuPage.statusText(config: config(bot), status: status("failed: denied")), "Connection failed")
        XCTAssertEqual(FeishuPage.statusText(config: config(bot), status: status("")), "Disconnected")

        let chats = [FeishuChatDTO(id: "oc_team", name: "Fugue Daily")]
        XCTAssertEqual(FeishuPage.targetDescription(config: config(bot), chats: chats),
                       "Send any message to the bot in Feishu to pair automatically")
        XCTAssertEqual(FeishuPage.targetDescription(config: config(bot.merging(["receive_id": "ou_me", "receive_id_type": "open_id"]) { $1 }),
                                                    chats: chats), "Direct Message")
        XCTAssertEqual(FeishuPage.targetDescription(config: config(bot.merging(["receive_id": "oc_team"]) { $1 }), chats: chats),
                       "Group · Fugue Daily")
        XCTAssertEqual(FeishuPage.targetDescription(config: config(bot.merging(["receive_id": "oc_other"]) { $1 }), chats: chats),
                       "Paired conversation")
        XCTAssertEqual(FeishuPage.targetDescription(config: config(bot.merging(["enabled": false]) { $1 }), chats: chats), "Sync paused")
    }

    func testAGrantSaysItsScopeQuotaAndExpiry() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let soon = ISO8601DateFormatter().string(from: now.addingTimeInterval(90))
        let limited = FeishuGrantDTO(id: "g1", granteeOpenID: "ou_a", granteeName: "Li Lei", scope: "topic", chatID: "oc_1",
                                     remainingMessages: 5, expiresAt: soon)
        XCTAssertEqual(FeishuPage.grantSummaryLine(limited, now: now), "This thread · 5 msg(s) left · 2 min left")
        let open = FeishuGrantDTO(id: "g2", granteeOpenID: "ou_b", granteeName: "", scope: "chat", chatID: "oc_1",
                                  remainingMessages: nil, expiresAt: nil)
        XCTAssertEqual(FeishuPage.grantSummaryLine(open, now: now), "This group · Unlimited msgs · No expiry")
    }

    func testTheTargetIsCheckedBeforeItIsSent() async throws {
        let (store, transport) = SettingsFixtures.store()
        await store.start()
        transport.replies["feishu.update_config"] = ["ok": true]
        let before = transport.calls.count
        let refused = await store.setFeishuTarget("team chat")
        XCTAssertEqual(refused, "Enter a valid Feishu Chat ID (oc_…) or Open ID (ou_…), or leave empty to pair via DM.")
        XCTAssertFalse(transport.calls[before...].contains { $0.method == "feishu.update_config" }, "nothing is sent")

        func sent() throws -> [String: Any] {
            try XCTUnwrap(transport.lastParams("feishu.update_config")?["patch"] as? [String: Any])
        }
        let accepted = await store.setFeishuTarget(" oc_team ")
        XCTAssertNil(accepted)
        XCTAssertEqual(try sent()["receive_id"] as? String, "oc_team")
        XCTAssertEqual(try sent()["receive_id_type"] as? String, "chat_id")
        _ = await store.setFeishuTarget("ou_me")
        XCTAssertEqual(try sent()["receive_id_type"] as? String, "open_id")
        _ = await store.setFeishuTarget("")
        XCTAssertEqual(try sent()["receive_id"] as? String, "", "empty: pair again by direct message")
        store.stop()
    }

    func testTheBotsGroupsAreReadForTheTargetPickers() async throws {
        let (store, transport) = SettingsFixtures.store()
        await store.start()
        await store.refreshFeishuChats()
        XCTAssertEqual(store.feishuChats, [FeishuChatDTO(id: "oc_team", name: "Fugue Daily"), FeishuChatDTO(id: "oc_ops", name: "")])
        XCTAssertEqual(store.feishuChats.map(\.displayLabel), ["Fugue Daily (oc_team)", "oc_ops"])
        XCTAssertNotNil(transport.lastParams("feishu.cli", subcommand: "chats"))
        store.stop()
    }

    func testTheRelaysStateSaysWhyTheSettingsCouldNotBeRead() {
        XCTAssertEqual(RelayStatusLine.make(nil).text, "Reading Fugue Server's settings…")
        let failed = RelayStatusLine.make(nil, readError: "timed out")
        XCTAssertEqual(failed.text, "Cannot read Fugue Server's settings: timed out")
        XCTAssertTrue(failed.bad)
    }

    // MARK: Scheduled tasks

    func testTheDefaultsAreADraftThatApplySendsWhole() throws {
        let saved = ScheduleDefaultsDraft(schedule: ["default_target": "oc_room", "default_time_zone": "Asia/Shanghai",
                                                     "tab_idle_close_hours": 12, "max_run_hours": 4, "failure_alert_threshold": 3])
        XCTAssertTrue(saved.targetIsGroup)
        XCTAssertEqual(saved.targetGroupChatID, "oc_room")
        XCTAssertEqual(saved.titleTemplate, SchedulesPage.builtInTitleTemplate, "an unset template shows the built-in one")
        XCTAssertEqual(saved.workspaceName, "Scheduled Tasks")
        XCTAssertFalse(saved.isDirty(comparedTo: saved))

        var draft = saved
        draft.maxRunHours = " 6 "
        draft.timeZone = "system"
        draft.targetIsGroup = false
        XCTAssertTrue(draft.isDirty(comparedTo: saved))
        let patch = try draft.patch().get()
        XCTAssertEqual(patch["default_target"] as? String, "direct")
        XCTAssertEqual(patch["max_run_hours"] as? Double, 6)
        XCTAssertTrue(patch["default_time_zone"] is NSNull, "the system's zone clears the default")
        XCTAssertEqual(patch["failure_alert_threshold"] as? Int, 3)
        XCTAssertEqual(patch["workspace_name"] as? String, "Scheduled Tasks")

        func message(_ change: (inout ScheduleDefaultsDraft) -> Void) -> String? {
            var draft = saved
            change(&draft)
            if case .failure(let invalid) = draft.patch() { return invalid.message }
            return nil
        }
        XCTAssertEqual(message { $0.targetGroupChatID = "team" }, "Group target chat ID must start with oc_: team")
        XCTAssertEqual(message { $0.titleTemplate = "  " }, "Global default title template cannot be empty.")
        XCTAssertEqual(message { $0.timeZone = "Mars/Olympus" },
                       "Invalid time zone 'Mars/Olympus'. Use a valid IANA time zone (e.g. Asia/Singapore).")
        XCTAssertEqual(message { $0.tabIdleCloseHours = "-1" },
                       "Tab idle close hours must be a non-negative number (0 disables auto-close).")
        XCTAssertEqual(message { $0.maxRunHours = "0" }, "Max run hours must be a positive number.")
        XCTAssertEqual(message { $0.failureAlertThreshold = "0" },
                       "Failure alert threshold must be an integer greater than or equal to 1.")
    }

    func testTheEditorsTriggerFieldAndTargetFollowTheirKind() {
        let model = ScheduleEditorModel(defaultAgent: "claude")
        XCTAssertEqual(ScheduleEditorModel.TriggerKind.allCases.map(\.label), ["Cron", "One-shot", "Interval"])
        XCTAssertEqual(model.validationError, "Schedule name cannot be empty.")
        model.name = "Brief"
        XCTAssertEqual(model.validationError, "Schedule prompt cannot be empty.")
        model.prompt = "Summarise"
        XCTAssertNil(model.validationError)

        model.triggerKind = .interval
        model.triggerExpression = "abc"
        XCTAssertEqual(model.validationError, "Interval must be a positive integer number of minutes.")
        model.triggerExpression = "45"
        XCTAssertEqual(model.minutes, 45)
        XCTAssertEqual(model.fields["trigger"] as? NSDictionary, ["interval": ["minutes": 45]] as NSDictionary)

        model.triggerKind = .once
        model.triggerExpression = "soon"
        XCTAssertEqual(model.validationError, "One-shot time must be a valid date and time (for example 2026-12-15 09:00 or ISO 8601).")
        model.triggerExpression = "2026-12-15 09:00"
        XCTAssertNil(model.validationError)
        model.calendarID = "cn"
        XCTAssertNil(model.fields["calendarID"], "a one-shot task follows no calendar")

        XCTAssertEqual(model.target, "inherit")
        model.targetMode = .group
        model.targetGroupChatID = "team"
        XCTAssertEqual(model.validationError, "Group target chat ID must start with oc_: team")
        model.targetGroupChatID = " oc_team "
        XCTAssertNil(model.validationError)
        XCTAssertEqual(model.fields["target"] as? String, "oc_team")
        model.targetMode = .direct
        XCTAssertEqual(model.fields["target"] as? String, "direct")
    }

    func testATasksRunsAndItsExpiredCalendarAreReadFromTheServer() async throws {
        let (store, transport) = SettingsFixtures.store()
        await store.start()
        XCTAssertEqual(store.expiredCalendarTaskIDs, ["t3"])
        XCTAssertEqual(SchedulesPage.chinaCalendarToday(store.workCalendars), "China Statutory Work Calendar: Rest day (2026-12-12)")
        ServerSettingsLocalization.language = .simplifiedChinese
        XCTAssertEqual(SchedulesPage.chinaCalendarToday(store.workCalendars), "中国法定工作日历：休息日（2026-12-12）")
        ServerSettingsLocalization.language = .english
        XCTAssertNil(SchedulesPage.chinaCalendarToday([WorkCalendarDTO(id: "cn", label: "cn")]), "an older server says nothing of today")

        let runs = await store.scheduledTaskRuns(id: "t1", limit: 30)
        let args = try XCTUnwrap(transport.lastParams("feishu.schedule.cli", subcommand: "schedule.runs")?["args"] as? [String: Any])
        XCTAssertEqual(args["id"] as? String, "t1")
        XCTAssertEqual(args["limit"] as? Int, 30)
        XCTAssertEqual(runs.map(\.id), ["r3", "r2"])
        XCTAssertEqual(runs[0].runNumber, 3)
        XCTAssertEqual(runs[0].outcome, "completed")
        XCTAssertEqual(runs[0].detail, "Posted the brief.")
        XCTAssertNotNil(runs[0].completedAt)
        XCTAssertEqual(runs[1].triggerKind, "manual")
        XCTAssertNil(runs[1].completedAt)
        store.stop()
    }

    /// On this checkout's server (skipped until `server/` is built): the reads the aligned pages
    /// added answer in the shape the store expects, and the target and the defaults are kept.
    func testTheAddedReadsAndWritesWorkOnThisCheckoutsServer() async throws {
        let server = try ScratchFugueServer.start()
        defer { server.stop() }
        let store = server.store()
        await store.start()
        defer { store.stop() }
        guard store.supports(ServerSettingsFeature.feishuSchedules), store.supports(ServerSettingsFeature.feishuConfigPatch) else {
            throw XCTSkip("fugue-server predates the scheduled tasks' settings: rebuild it")
        }

        // What today is in the China calendar.
        let china = try XCTUnwrap(store.workCalendars.first { $0.id == "cn" })
        XCTAssertNotNil(china.todayStatus, "schedule.calendars says what today is")
        XCTAssertNotNil(SchedulesPage.chinaCalendarToday(store.workCalendars))

        // A task following that calendar: listed with its calendar's state, and no runs yet.
        let model = ScheduleEditorModel(defaultAgent: "claude")
        model.name = "Brief"
        model.prompt = "Summarise"
        model.cron = "0 9 * * 1-5"
        model.calendarID = "cn"
        let added = await store.addScheduledTask(model.fields)
        XCTAssertTrue(added, store.errors[.feishuSchedules] ?? "")
        let task = try XCTUnwrap(store.schedules?.tasks.first)
        let list = try await server.call("feishu.schedule.cli", ["subcommand": "schedule.list", "args": [String: Any]()])
        let listed = try XCTUnwrap((list["tasks"] as? [[String: Any]])?.first { $0["id"] as? String == task.id })
        XCTAssertEqual(listed["calendar_expired"] as? Bool, false, "the list says whether the task's calendar ran out")
        XCTAssertEqual(store.expiredCalendarTaskIDs, [])
        let runs = try await server.call("feishu.schedule.cli", ["subcommand": "schedule.runs", "args": ["id": task.id, "limit": 5]])
        XCTAssertEqual((runs["runs"] as? [Any])?.count, 0, "a task that never ran has an empty history")
        let read = await store.scheduledTaskRuns(id: task.id, limit: 5)
        XCTAssertEqual(read, [])

        // The target chat and the defaults, sent as the pages send them.
        let refused = await store.setFeishuTarget("oc_team")
        XCTAssertNil(refused)
        XCTAssertEqual(store.feishuConfig?.receiveID, "oc_team")
        XCTAssertEqual(store.feishuConfig?.receiveIDType, "chat_id")
        var draft = ScheduleDefaultsDraft(schedule: store.feishuConfig?.schedule ?? [:])
        draft.maxRunHours = "6"
        draft.useDedicatedWorkspace = true
        draft.workspaceName = "Nightly"
        draft.targetIsGroup = true
        draft.targetGroupChatID = "oc_room"
        let applied = await store.patchFeishu(["schedule": try draft.patch().get()])
        XCTAssertTrue(applied, store.errors[.feishu] ?? "")
        let saved = ScheduleDefaultsDraft(schedule: store.feishuConfig?.schedule ?? [:])
        XCTAssertEqual(saved.maxRunHours, "6")
        XCTAssertTrue(saved.useDedicatedWorkspace)
        XCTAssertEqual(saved.workspaceName, "Nightly")
        XCTAssertEqual(saved.targetGroupChatID, "oc_room")
        XCTAssertFalse(draft.isDirty(comparedTo: saved), "what was applied reads back as saved")
    }

    // MARK: Remote hosts

    func testANewWebHostNeedsItsTokenAndAPastedLinkGivesIt() {
        let model = HostEditorModel()
        XCTAssertTrue(model.submitDisabled, "no address yet")
        model.address = "ssh://me@devbox"
        XCTAssertEqual(model.kind, "ssh")
        XCTAssertFalse(model.tokenRequired)
        XCTAssertFalse(model.submitDisabled)

        model.address = "https://relay.example.com/t/mac-studio-01"
        XCTAssertEqual(model.kind, "https")
        XCTAssertTrue(model.tokenRequired)
        XCTAssertTrue(model.submitDisabled, "Connect waits for the token")
        // A pairing link pasted over it (many characters at once): the token moves to its field
        // and the address becomes the one that is saved.
        let before = model.address
        model.address = "https://relay.example.com/t/mac-studio-01/mobile?token=secret"
        model.addressChanged(from: before)
        XCTAssertEqual(model.address, "https://relay.example.com/t/mac-studio-01", "the token and the page's path leave the address")
        XCTAssertEqual(model.token, "secret")
        XCTAssertFalse(model.submitDisabled)

        // The same link typed by hand (a character at a time) stays as typed; its token fills the
        // empty token field, and one already typed there is kept.
        let typed = HostEditorModel()
        let link = "http://10.0.0.2:14580/?token=abc"
        typed.address = String(link.dropLast())
        typed.addressChanged(from: String(link.dropLast(2)))
        XCTAssertEqual(typed.token, "ab")
        typed.address = link
        typed.addressChanged(from: String(link.dropLast()))
        XCTAssertEqual(typed.address, link, "a typed link is left as typed")
        XCTAssertEqual(typed.token, "ab", "a token already in the field is kept")
        XCTAssertFalse(typed.submitDisabled)
    }

    func testADiscoveredHostThatAsksForNoTokenConnectsWithoutOne() {
        let open = HostEditorModel(address: "http://10.0.0.2:14580", choices: [.init(title: "Direct", address: "http://10.0.0.2:14580")],
                                   authRequired: false)
        XCTAssertFalse(open.tokenRequired)
        XCTAssertFalse(open.submitDisabled)
        let guarded = HostEditorModel(address: "http://10.0.0.2:14580", choices: [.init(title: "Direct", address: "http://10.0.0.2:14580")])
        XCTAssertTrue(guarded.tokenMissing, "unknown: ask for the token")
        guarded.address = "http://10.0.0.9:14580"
        XCTAssertTrue(guarded.tokenRequired, "an address typed over the discovered one is a host like any other")
    }

    func testAQRCodeFillsTheDialogOrSaysWhyNot() {
        let model = HostEditorModel()
        model.importQR(nil)
        XCTAssertEqual(model.error, "The clipboard holds no image. Copy a screenshot of the QR code first.")
        model.importQR([])
        XCTAssertEqual(model.error, "No QR code found in that image.")
        model.importQR(["hello", "https://relay.example.com/t/mac-studio-01/mobile?token=abc"])
        XCTAssertNil(model.error)
        XCTAssertEqual(model.address, "https://relay.example.com/t/mac-studio-01")
        XCTAssertEqual(model.token, "abc")
        XCTAssertEqual(model.note, "Address read from the QR code. Token filled in from the QR code.")
        // A code for another host wins over the address in the dialog, and the note says so.
        XCTAssertTrue(model.importQR(["http://10.0.0.2:14580"]), "no token in the code: the token is still to type")
        XCTAssertEqual(model.address, "http://10.0.0.2:14580")
        XCTAssertEqual(model.note, "The QR code points to http://10.0.0.2:14580, not https://relay.example.com/t/mac-studio-01: "
            + "using the QR code's address. It holds no token: enter the server's token.")
        let empty = HostEditorModel()
        XCTAssertTrue(empty.importQR(["http://10.0.0.2:14580"]))
        XCTAssertEqual(empty.note, "Address read from the QR code. It holds no token: enter the server's token.")
        empty.importQR(["not an address"])
        XCTAssertEqual(empty.error, "The QR code does not hold a Fugue address: not an address")
    }
}
