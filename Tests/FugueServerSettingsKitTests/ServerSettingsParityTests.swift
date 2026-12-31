import Foundation
import XCTest
@testable import FugueServerSettingsKit
import FugueTestDefaults

/// The server-level items the Terminal's Settings have that the shared settings gained for
/// parity: Feishu writes as patches, the user OAuth, the bot permissions and their one-scan grant,
/// the card footer script, the schedule editor's fields and defaults, and the menu bar helper's
/// status menu (moved from the Terminal's status item).
@MainActor
final class ServerSettingsParityTests: XCTestCase {
    override func tearDown() {
        ServerSettingsLocalization.language = .english
        super.tearDown()
    }

    func testPersonalTriggerStatusRequiresTheFeatureAndUsesCatalogEfforts() async throws {
        let (store, transport) = SettingsFixtures.store(features: [])
        await store.start()
        defer { store.stop() }
        let status = try await store.personalTriggerStatus()
        XCTAssertNil(status)
        XCTAssertEqual(transport.count("feishu.personal_trigger.status"), 0)
        XCTAssertEqual(PersonalTriggerStatus.entries("/fugue, /ai\n/help"), ["/fugue", "/ai", "/help"])
        let agent = TriggerAgent(id: "agy", models: [.init(id: "example-high", label: nil, efforts: ["low"])],
                                 capabilities: ["default": .init(efforts: ["low", "medium", "high", "max"])])
        XCTAssertTrue(agent.efforts(for: "example-high").isEmpty)
        XCTAssertEqual(agent.efforts(for: ""), ["low", "medium", "high", "max"])
    }

    // MARK: Feishu writes

    func testAPatchMergesIntoTheCurrentSettingsLikeTheServer() {
        let current: [String: Any] = [
            "enabled": true, "app_id": "cli_a", "saved": true, "web_terminal_relay_host": "relay",
            "bridge": ["group_mention_free": false, "default_launcher_agent": "codex"],
            "schedule": ["default_time_zone": "Asia/Shanghai", "max_run_hours": 4],
        ]
        let merged = FeishuConfigDocument.merging([
            "show_tools": false,
            "bridge": ["default_launcher_agent": "claude"],
            "schedule": ["default_time_zone": NSNull()],
            "web_terminal_relay_host": "ignored", "saved": false,
        ], into: current)
        XCTAssertEqual(merged["show_tools"] as? Bool, false)
        XCTAssertEqual(merged["app_id"] as? String, "cli_a", "untouched fields stay")
        XCTAssertEqual(merged["bridge"] as? NSDictionary, ["group_mention_free": false, "default_launcher_agent": "claude"] as NSDictionary)
        XCTAssertEqual(merged["schedule"] as? NSDictionary, ["max_run_hours": 4] as NSDictionary, "null removes a key")
        XCTAssertEqual(merged["web_terminal_relay_host"] as? String, "relay", "the relay is not the Feishu settings'")
        XCTAssertNil(merged["saved"])
    }

    func testAnOlderServerGetsItsCurrentSettingsWithOnlyTheChangeMergedIn() async throws {
        let (store, transport) = SettingsFixtures.store(features: ["settings_events.v1", "feishu_schedules.v1"])
        transport.replies["feishu.set_config"] = ["enabled": true]
        await store.start()
        // Another client changed a field after this store read the settings.
        var changed = try XCTUnwrap(transport.replies["feishu.get_config"] as? [String: Any])
        var bridge = changed["bridge"] as? [String: Any] ?? [:]
        bridge["group_mention_free"] = false
        changed["bridge"] = bridge
        transport.replies["feishu.get_config"] = changed

        await store.setFeishuBridge("repost_finished_turn_cards", true)
        XCTAssertEqual(transport.count("feishu.update_config"), 0)
        let sent = try XCTUnwrap(transport.lastParams("feishu.set_config"))
        let sentBridge = try XCTUnwrap(sent["bridge"] as? [String: Any])
        XCTAssertEqual(sentBridge["repost_finished_turn_cards"] as? Bool, true)
        XCTAssertEqual(sentBridge["group_mention_free"] as? Bool, false, "the other client's change, read right before, is kept")
        XCTAssertEqual(sent["web_terminal_relay_host"] as? String, "")
        store.stop()
    }

    func testPersonalStatusDefaultsToCacheAndKeepsProviderFeedback() async throws {
        let (store, transport) = SettingsFixtures.store(features: ["feishu_send_as_user.v1", "feishu_send_as_user_plugins.v1"])
        await store.start()
        defer { store.stop() }
        func probe() -> Bool? {
            let args = transport.lastParams("feishu.cli", subcommand: "user_send")?["args"] as? [String: Any]
            return args?["probe"] as? Bool
        }
        transport.replies["feishu.cli/user_send"] = ["reply": ["authorized": true,
            "transient_error": "Offline", "detail": " Showing saved account. "]]
        let cached = try await store.personalSendAuthorization("status")
        XCTAssertEqual(probe(), false)
        XCTAssertTrue(cached.account.authorized)
        XCTAssertEqual(cached.statusNote, "Offline\nShowing saved account.")
        transport.replies["feishu.cli/user_send"] = ["reply": ["authorized": true, "detail": "  "]]
        let refreshed = try await store.personalSendAuthorization("status", probe: true)
        XCTAssertEqual(probe(), true)
        XCTAssertNil(refreshed.statusNote)
    }

    func testPersonalSendProvidersAndQRSignIn() async throws {
        let (store, transport) = SettingsFixtures.store(features: ["feishu_send_as_user.v1", "feishu_send_as_user_plugins.v1"])
        transport.replies["feishu.send_as_user.providers"] = ["providers": [
            ["id": "builtin:openapi", "name": "Built-in", "valid": true],
            ["id": "plugin:sample", "name": "Example", "warning": "Test only", "auth_methods": ["qr"], "valid": true]
        ]]
        await store.start()
        defer { store.stop() }
        let providers = try await store.loadSendAsUserProviders()
        XCTAssertEqual(providers.last?.warning, "Test only")
        XCTAssertEqual(providers.last?.auth_methods, ["qr"])
        transport.replies["feishu.cli"] = ["reply": ["status": "qr_required", "login_id": "example",
            "qr_content": "sample", "dm_card_sent": true, "expires_at": "2030-01-01T00:00:00Z", "poll_interval_ms": 1500]]
        let response = try await store.personalSendAuthorization("login", deliverDM: true)
        let login = try XCTUnwrap(response.login)
        XCTAssertEqual(login.pollIntervalMs, 1500)
        XCTAssertTrue(login.dmCardSent)
        XCTAssertNotNil(ServerSettingsQRCode.image(for: login.qrContent, dimension: 144))
        func args() -> [String: Any] { transport.lastParams("feishu.cli")?["args"] as? [String: Any] ?? [:] }
        XCTAssertEqual(args()["deliver_dm"] as? Bool, true)
        transport.replies["feishu.cli"] = ["reply": ["status": "completed", "authorized": true,
            "account": ["account_id": "123456", "display_name": "Example"]]]
        let status = try await store.pollPersonalSendLogin(login.loginID)
        XCTAssertEqual(status, "completed")
        XCTAssertEqual(args()["action"] as? String, "auth_poll")
        let summary = try await store.personalSendAuthorization("status")
        XCTAssertEqual(summary.account.user, "Example · 123456")
        try await store.cancelPersonalSendLogin(login.loginID)
        XCTAssertEqual(args()["action"] as? String, "auth_cancel")
        XCTAssertEqual(args()["login_id"] as? String, "example")
    }

    func testPersonalSendingOnlyUsesItsOwnUserAuthorization() async throws {
        let (store, transport) = SettingsFixtures.store(features: ["feishu_send_as_user.v1", "feishu_config_patch.v1"])
        await store.start()
        defer { store.stop() }
        XCTAssertFalse(store.feishuConfig?.bridgeBool("allow_send_as_user", default: false) ?? false)
        XCTAssertFalse(FeishuScopes.required.contains("im:message.send_as_user"))
        let url = FeishuScopes.consoleURL(domain: "lark", appID: "cli_example", scope: "im:message", user: true)
        XCTAssertTrue(url?.absoluteString.contains("token_type=user") == true)
        transport.replies["feishu.cli"] = ["reply": ["authorized": true, "account": ["user_name": "Example"],
                                                    "user_scopes": ["status": "missing", "missing": ["im:message"]]]]
        let result = try await store.personalSendAuthorization("status")
        XCTAssertEqual(result.account.user, "Example")
        XCTAssertEqual(result.audit?.missing, ["im:message"])
        XCTAssertEqual(transport.lastParams("feishu.cli")?["subcommand"] as? String, "user_send")
        XCTAssertNil(store.userOAuth)
        _ = try await store.personalSendAuthorization("revoke")
        XCTAssertEqual((transport.lastParams("feishu.cli")?["args"] as? [String: Any])?["action"] as? String, "auth_revoke")
    }

    // MARK: User OAuth

    func testTheUserOAuthIsReadAndActedOnThroughTheServersCLI() async throws {
        let (store, transport) = SettingsFixtures.store()
        await store.start()
        let status = try XCTUnwrap(store.userOAuth)
        XCTAssertTrue(status.authorized)
        XCTAssertEqual(status.user, "Han Meimei")
        XCTAssertEqual(status.scopeCount, 3)
        XCTAssertEqual(status.redirectURI, "http://127.0.0.1:14580/oauth/feishu/callback")
        XCTAssertNotNil(status.refreshExpiresAt)
        XCTAssertEqual(transport.lastParams("feishu.cli")?["subcommand"] as? String, "auth")

        transport.replies["feishu.cli"] = ["reply": ["status": "authorization_required", "authorized": false,
                                                     "auth_url": "https://accounts.feishu.cn/open-apis/authen/v1/authorize?x=1"]]
        var opened: URL?
        let feedback = await store.userOAuthAction("login", force: true) { opened = $0 }
        XCTAssertEqual(opened?.host, "accounts.feishu.cn")
        XCTAssertFalse(feedback.isError)
        XCTAssertEqual(feedback.message, "Opened Feishu authorization in your browser. Complete consent to finish.")
        let args = try XCTUnwrap(transport.calls.last { $0.method == "feishu.cli" && ($0.params["args"] as? [String: Any])?["auth_action"] as? String == "login" }?.params["args"] as? [String: Any])
        XCTAssertEqual(args["force"] as? Bool, true)

        transport.replies["feishu.cli"] = ["failure": ["message": "Not authorized", "code": "unauthorized"]]
        let failed = await store.userOAuthAction("refresh") { _ in }
        XCTAssertTrue(failed.isError)
        XCTAssertEqual(failed.message, "Not authorized")

        // Without `feishu_oauth.v1` there is nothing to read.
        let (older, _) = SettingsFixtures.store(features: ["settings_events.v1"])
        await older.start()
        XCTAssertNil(older.userOAuth)
        older.stop()
        store.stop()
    }

    // MARK: Bot permissions

    func testThePermissionAuditAndItsGrantAskForTheMissingScopes() async throws {
        let (store, transport) = SettingsFixtures.store()
        transport.replies["feishu.registration.begin"] = ["registration_id": "r1", "verification_url": "https://open.feishu.cn/page/x", "interval": 5]
        await store.start()
        await store.auditFeishuPermissions()
        let audit = try XCTUnwrap(store.permissionAudit)
        XCTAssertEqual(audit.status, "missing")
        XCTAssertTrue(audit.needsAttention)
        XCTAssertEqual(audit.summary, "2 permission(s) missing. Scan to grant them or open in Feishu Console.")

        let begun = try await store.beginPermissionTopUp()
        XCTAssertEqual(begun.id, "r1")
        let params = try XCTUnwrap(transport.lastParams("feishu.registration.begin"))
        XCTAssertEqual(params["existing_app_id"] as? String, "cli_a1b2c3")
        XCTAssertEqual(params["scopes"] as? [String], ["im:message.group_msg", "im:chat:update"])
        XCTAssertEqual(FeishuScopes.consoleURL(domain: "lark", appID: "cli_a1b2c3", scope: "im:chat:update")?.absoluteString,
                       "https://open.larksuite.com/app/cli_a1b2c3/auth?q=im:chat:update&op_from=openapi&token_type=tenant")

        transport.replies["feishu.permissions.audit"] = ["status": "complete", "required_count": 14, "granted_count": 14, "missing": []]
        await store.auditFeishuPermissions()
        XCTAssertEqual(store.permissionAudit?.summary, "All 14 required permissions enabled (including @-free group thread replies and images)")
        XCTAssertNil(store.permissionAudit?.scopesToRequest, "a complete bot asks for every scope again")
        store.stop()
    }

    // MARK: Card footer script

    func testTheCardFooterScriptIsTestedOnTheServer() async throws {
        let (store, transport) = SettingsFixtures.store()
        await store.start()
        let ok = await store.testCardFooterScript("~/.fugue/scripts/card-footer.sh")
        XCTAssertEqual(ok.segments, ["build ✓", "ctx 42%"])
        XCTAssertEqual(transport.lastParams("feishu.card_footer.test")?["refresh_seconds"] as? Int, 30)
        transport.replies["feishu.card_footer.test"] = ["ok": false, "segments": [], "message": "Script failed or timed out."]
        let failed = await store.testCardFooterScript("false")
        XCTAssertNil(failed.segments)
        XCTAssertEqual(failed.message, "Script failed or timed out.")
        store.stop()
    }

    // MARK: Scheduled tasks

    func testTheScheduleEditorSendsEveryFieldTheTerminalHas() throws {
        let model = ScheduleEditorModel(defaultAgent: "codex")
        model.name = "Weekly"
        model.prompt = "Report"
        model.cron = "30 17 * * 5"
        model.timeZone = "Asia/Singapore"
        model.calendarID = "cn"
        model.calendarDayType = "restday"
        model.effort = "high"
        model.titleTemplate = "📊 {{name}}"
        model.preconditionEnabled = true
        model.preconditionScript = "echo 1"
        model.silent = true
        model.missedAlert = false
        model.tabIdleCloseHours = "2"
        let fields = model.fields
        XCTAssertEqual(fields["trigger"] as? NSDictionary, ["cron": ["expression": "30 17 * * 5", "timeZoneID": "Asia/Singapore"]] as NSDictionary)
        XCTAssertEqual(fields["calendarID"] as? String, "cn")
        XCTAssertEqual(fields["calendarDayType"] as? String, "restday")
        XCTAssertEqual(fields["effort"] as? String, "high")
        XCTAssertEqual(fields["titleTemplate"] as? String, "📊 {{name}}")
        XCTAssertEqual(fields["precondition"] as? NSDictionary, ["script": "echo 1", "enabled": true] as NSDictionary)
        XCTAssertEqual(fields["silent"] as? Bool, true)
        XCTAssertEqual(fields["missedAlert"] as? Bool, false)
        XCTAssertEqual(fields["tabIdleCloseHours"] as? Double, 2)

        // Editing a task: emptied fields clear, a precondition is set or cleared as the server takes it.
        let (store, _) = SettingsFixtures.store()
        _ = store
        let data = try JSONSerialization.data(withJSONObject: (SettingsFixtures.replies()["feishu.schedule.state"] as! [String: Any])["tasks"]!)
        let tasks = try JSONDecoder().decode([ScheduledTaskDTO].self, from: data)
        let weekly = try XCTUnwrap(tasks.first { $0.id == "t3" })
        let edit = ScheduleEditorModel(task: weekly)
        XCTAssertEqual(edit.timeZone, "Asia/Singapore")
        XCTAssertEqual(edit.calendarID, "cn")
        XCTAssertEqual(edit.effort, "high")
        XCTAssertEqual(edit.titleTemplate, "📊 {{name}} {{week}}")
        XCTAssertTrue(edit.preconditionEnabled)
        XCTAssertTrue(edit.silent)
        XCTAssertEqual(edit.tabIdleCloseHours, "2")
        edit.preconditionScript = ""
        edit.effort = ""
        edit.calendarID = ""
        edit.titleTemplate = ""
        edit.tabIdleCloseHours = ""
        let patch = edit.patch
        XCTAssertEqual(patch["precondition"] as? String, "clear")
        XCTAssertEqual(patch["effort"] as? String, "")
        XCTAssertEqual(patch["calendarID"] as? String, "")
        XCTAssertEqual(patch["titleTemplate"] as? String, "")
        XCTAssertEqual(patch["tabIdleCloseHours"] as? String, "clear")
        edit.preconditionScript = "test -f ~/go && echo 1"
        edit.preconditionEnabled = false
        XCTAssertEqual(edit.patch["precondition"] as? NSDictionary,
                       ["set": ["script": "test -f ~/go && echo 1", "enabled": false]] as NSDictionary)
        // The task's own agent command is not on this page: the save names every field it shows
        // and not that one, which the server then keeps.
        var own = try XCTUnwrap(((SettingsFixtures.replies()["feishu.schedule.state"] as! [String: Any])["tasks"] as? [[String: Any]])?.first { $0["id"] as? String == "t3" })
        own["agentCommand"] = "claude-work --profile team"
        let ownTask = try JSONDecoder().decode(ScheduledTaskDTO.self, from: JSONSerialization.data(withJSONObject: own))
        XCTAssertEqual(ScheduleEditorModel(task: ownTask).patch as NSDictionary, ScheduleEditorModel(task: weekly).patch as NSDictionary)
        XCTAssertNil(ScheduleEditorModel(task: ownTask).patch["agentCommand"])
        // A once trigger has no calendar.
        edit.triggerKind = .once
        edit.calendarID = "cn"
        XCTAssertNil(edit.fields["calendarID"])
    }

    func testTheWorkCalendarsAndTheirAutoUpdateAreRead() async throws {
        let (store, transport) = SettingsFixtures.store()
        await store.start()
        XCTAssertEqual(store.workCalendars.map(\.id), ["cn"])
        XCTAssertEqual(store.calendarAutoUpdate?.coverageEnd, "2026-12-31")
        XCTAssertNotNil(transport.lastParams("feishu.schedule.cli", subcommand: "schedule.calendars"))
        await store.reloadWorkCalendars(refresh: true)
        let args = transport.lastParams("feishu.schedule.cli", subcommand: "schedule.calendars")?["args"] as? [String: Any]
        XCTAssertEqual(args?["refresh"] as? Bool, true)
        store.stop()
    }

    // MARK: The helper's status menu

    func testTheHelpersStatusMenuSaysWhatTheTerminalsDid() throws {
        let data = try JSONSerialization.data(withJSONObject: SettingsFixtures.replies()["server.info"]!)
        let info = try JSONDecoder().decode(ServerInfoDTO.self, from: data)
        let summary = ServerStatusSummary(running: true, info: info)
        // This server reports no build; one that does names it after the version.
        XCTAssertEqual(summary.headline, "Fugue Server is running · v0.9.3")
        var built = info
        built.build = "985"
        XCTAssertEqual(ServerStatusSummary(running: true, info: built).headline, "Fugue Server is running · v0.9.3 (985)")
        built.build = ""
        XCTAssertEqual(ServerStatusSummary(running: true, info: built).headline, "Fugue Server is running · v0.9.3")
        XCTAssertEqual(summary.feishuLine, "Feishu: connected (Fugue Bot)")
        XCTAssertEqual(summary.pairing, .reachable(url: "https://relay.example.com/t/mac-1234/mobile?token=s3cr3t-token", viaRelay: true))
        XCTAssertEqual(summary.pairing?.caption, "Scan with your phone (through the relay)")

        let stopped = ServerStatusSummary(running: false, info: nil)
        XCTAssertEqual(stopped.headline, "Fugue Server is stopped")
        XCTAssertNil(stopped.pairing)

        let loopback = MobilePairingState(pairing: .init(url: nil, via: "none", reason: "loopback_only", relay_state: "connecting"))
        XCTAssertEqual(loopback, .loopbackOnly(relayState: "connecting"))
        XCTAssertTrue(loopback.offersLANAccess)
        XCTAssertEqual(MobilePairingState(pairing: .init(reason: "no_lan_address")), .noLANAddress)
        XCTAssertFalse(MobilePairingState(pairing: .init(reason: "no_listener")).offersLANAccess)
        XCTAssertEqual(MobilePairingState(pairing: nil, relayState: "disconnected"), .loopbackOnly(relayState: nil))
    }

    func testTheNewItemsAreWordedInChineseAsTheTerminalWordsThem() {
        ServerSettingsLocalization.language = .simplifiedChinese
        XCTAssertEqual(SL("Bot Permissions"), "机器人权限")
        XCTAssertEqual(SL("User OAuth for Agents"), "Agent 托管飞书用户授权")
        XCTAssertEqual(SL("Custom card footer script"), "卡片底部自定义扩展脚本")
        XCTAssertEqual(SL("Fixed message suffix"), "固定消息后缀")
        XCTAssertEqual(SL("🤖 Sent by AI, for reference only"), "🤖 AI 代发，仅供参考")
        XCTAssertEqual(SL("Advanced"), "高级")
        XCTAssertEqual(SL("Enable precondition script"), "启用前置条件脚本")
        XCTAssertEqual(SL("Pair Mobile Device"), "配对移动端")
        XCTAssertEqual(SL("Settings…"), "设置…")
        // The two tables never word the same key differently.
        for (key, value) in ServerSettingsStrings.zhHansParity {
            if let earlier = ServerSettingsStrings.zhHans[key] { XCTAssertEqual(earlier, value, key) }
        }
    }

    // MARK: A real fugue-server

    /// Each new item changed through one store reaches the server and shows in another store.
    func testTheParityItemsReachTheServerAndShowInAnotherStore() async throws {
        let server = try ScratchFugueServer.start()
        defer { server.stop() }
        let editor = server.store()
        let viewer = server.store(pollInterval: 0.5)
        await editor.start()
        await viewer.start()
        guard editor.supports(ServerSettingsFeature.feishuConfigPatch) else {
            throw XCTSkip("fugue-server predates feishu_config_patch.v1: rebuild it")
        }

        XCTAssertTrue(editor.supports(ServerSettingsFeature.feishuPersonalTrigger))
        let trigger = try await editor.personalTriggerStatus()
        XCTAssertEqual(trigger?.enabled, false)
        XCTAssertEqual(trigger?.supported, false)
        await editor.setFeishuBridge("personal_trigger_idle_close_minutes", 5000)
        await editor.setFeishuBridge("personal_trigger_max_idle_tabs", 0)
        try await waitUntil("trigger tab limits reach the other store") {
            viewer.feishuConfig?.bridge["personal_trigger_idle_close_minutes"] as? Int == 4320
                && viewer.feishuConfig?.bridge["personal_trigger_max_idle_tabs"] as? Int == 0
        }
        await editor.setFeishuBridge("personal_trigger_context_messages", 62)
        try await waitUntil("trigger context clamped by the server") {
            viewer.feishuConfig?.bridge["personal_trigger_context_messages"] as? Int == 50
        }
        XCTAssertTrue(editor.supports(ServerSettingsFeature.feishuSendAsUser))
        XCTAssertTrue(editor.supports(ServerSettingsFeature.feishuSendAsUserPlugins))
        let providers = try await editor.loadSendAsUserProviders()
        XCTAssertEqual(providers.map(\.id), ["builtin:openapi"])
        XCTAssertFalse(viewer.feishuConfig?.bridgeBool("allow_send_as_user", default: false) ?? false)
        await editor.setFeishuBridge("allow_send_as_user", true)
        try await waitUntil("the owner opt-in reaches the other settings window") {
            viewer.feishuConfig?.bridgeBool("allow_send_as_user", default: false) == true
        }
        XCTAssertTrue(editor.supports(ServerSettingsFeature.feishuSendAsUserFooter))
        XCTAssertNil(viewer.feishuConfig?.bridge["send_as_user_footer"])
        for suffix in ["🤖 AI draft", ""] {
            await editor.setFeishuBridge("send_as_user_footer", suffix)
            try await waitUntil("the fixed suffix reaches the other settings window") {
                viewer.feishuConfig?.bridge["send_as_user_footer"] as? String == suffix
            }
        }
        await editor.setFeishuBridge("allow_send_as_user", false)

        // Reposting finished replies, mention-free groups, card footer script: `bridge` settings.
        await editor.setFeishuBridge("repost_finished_turn_cards", true)
        await editor.setFeishuBridge("group_mention_free", false)
        await editor.patchFeishu(["bridge": ["card_footer_extension_command": "echo hi", "card_footer_extension_refresh_seconds": 45]])
        let bridge = try await server.call("feishu.get_config")["bridge"] as? [String: Any] ?? [:]
        XCTAssertEqual(bridge["repost_finished_turn_cards"] as? Bool, true)
        XCTAssertEqual(bridge["group_mention_free"] as? Bool, false)
        XCTAssertEqual(bridge["card_footer_extension_command"] as? String, "echo hi")
        XCTAssertEqual((bridge["card_footer_extension_refresh_seconds"] as? NSNumber)?.intValue, 45)
        try await waitUntil("the other store shows the bridge settings") {
            viewer.feishuConfig?.bridgeBool("repost_finished_turn_cards", default: false) == true
                && viewer.feishuConfig?.bridgeBool("group_mention_free", default: true) == false
                && viewer.feishuConfig?.bridge["card_footer_extension_command"] as? String == "echo hi"
        }

        // Schedule defaults.
        await editor.setFeishuSchedulePreference("default_title_template", "🔔 {{name}}")
        await editor.setFeishuSchedulePreference("default_time_zone", "Asia/Singapore")
        await editor.setFeishuSchedulePreference("failure_alert_threshold", 5)
        try await waitUntil("the other store shows the schedule defaults") {
            viewer.feishuConfig?.schedule["default_title_template"] as? String == "🔔 {{name}}"
                && viewer.feishuConfig?.schedule["default_time_zone"] as? String == "Asia/Singapore"
                && (viewer.feishuConfig?.schedule["failure_alert_threshold"] as? NSNumber)?.intValue == 5
        }
        await editor.setFeishuSchedulePreference("default_time_zone", nil)
        try await waitUntil("the cleared time zone shows") { viewer.feishuConfig?.schedule["default_time_zone"] == nil }

        // A task with every field the Terminal's editor has.
        let model = ScheduleEditorModel(defaultAgent: "claude")
        model.name = "Weekly"
        model.prompt = "Write the report"
        model.cron = "30 17 * * 5"
        model.timeZone = "Asia/Singapore"
        model.calendarID = "cn"
        model.effort = "high"
        model.titleTemplate = "📊 {{name}}"
        model.preconditionEnabled = true
        model.preconditionScript = "echo 1"
        model.silent = true
        let added = await editor.addScheduledTask(model.fields)
        XCTAssertTrue(added, editor.errors[.feishuSchedules] ?? "")
        try await waitUntil("the other store lists the task") { viewer.schedules?.tasks.first?.name == "Weekly" }
        let task = try XCTUnwrap(viewer.schedules?.tasks.first)
        XCTAssertEqual(task.trigger.timeZoneID, "Asia/Singapore")
        XCTAssertEqual(task.calendarID, "cn")
        XCTAssertEqual(task.effort, "high")
        XCTAssertEqual(task.titleTemplate, "📊 {{name}}")
        XCTAssertEqual(task.precondition?.script, "echo 1")
        XCTAssertTrue(task.silent)
        let edit = ScheduleEditorModel(task: task)
        edit.preconditionScript = ""
        edit.effort = ""
        edit.silent = false
        let updated = await editor.updateScheduledTask(id: task.id, patch: edit.patch)
        XCTAssertTrue(updated, editor.errors[.feishuSchedules] ?? "")
        try await waitUntil("the other store shows the edit") {
            viewer.schedules?.tasks.first?.precondition == nil && viewer.schedules?.tasks.first?.silent == false
                && viewer.schedules?.tasks.first?.effort == nil
        }
        XCTAssertFalse(editor.workCalendars.isEmpty, "the server lists its work calendars")

        // The footer script runs on the server's machine; a bot-less server says so for the audit.
        if editor.supports(ServerSettingsFeature.feishuCardFooterTest) {
            let result = await editor.testCardFooterScript("echo build-ok")
            XCTAssertEqual(result.segments, ["build-ok"], result.message ?? "")
        }
        if editor.supports(ServerSettingsFeature.feishuPermissions) {
            await editor.auditFeishuPermissions()
            XCTAssertEqual(editor.permissionAudit?.status, "unconfigured")
        }
        editor.stop()
        viewer.stop()
    }
}
