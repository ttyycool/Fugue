import AppKit
import FugueCodingAgents
import SwiftUI
import XCTest
@testable import FugueServerSettingsKit
@testable import Fugue
import FugueTestDefaults

/// The server-level items the shared settings (Fugue Agents, the menu bar helper) gained for parity
/// with the Terminal's Settings, edited from both sides against one scratch fugue-server: a change
/// made through the shared settings (`ServerSettingsStore`) shows in the Terminal's model, and a
/// change made in the Terminal's Settings shows in the shared settings. Also the one-time handover
/// of a setting that moved into the server (the web terminal's skip-permissions). Runs
/// `server/target/debug/fugue-server` with Feishu off, so nothing reaches Feishu.
@MainActor
final class ServerSettingsParityTerminalTests: XCTestCase {
    private var proc: Process?
    private var stateDir: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var previousRuntime: FugueServerClient?
    private var clients: [FugueServerClient] = []
    private var stores: [ServerSettingsStore] = []

    override func setUp() async throws {
        try await super.setUp()
        suiteName = TestDefaults.name("fugue-server-settings-parity-" + UUID().uuidString)
        defaults = TestDefaults.suite(suiteName)
        previousRuntime = FugueServerRuntime.shared
    }

    override func tearDown() async throws {
        stores.forEach { $0.stop() }
        TerminalServerSettings.shared.resetForTesting()
        AddRemoteHostWindowController.shared.show = nil
        Localization.shared.set(.english)
        ServerSettingsLocalization.language = .english
        FugueServerRuntime.shared = previousRuntime
        FugueServerSettingsEvents.shared.attach(previousRuntime)
        clients.forEach { $0.disconnect() }
        if let proc, proc.isRunning {
            proc.terminate()
            proc.waitUntilExit()
        }
        if let stateDir { try? FileManager.default.removeItem(at: stateDir) }
        if let suiteName { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        try await super.tearDown()
    }

    private func runLoop(until timeout: TimeInterval, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    private func startServer() throws {
        let bin = TestServerBinary.url(.debug)
        guard FileManager.default.isExecutableFile(atPath: bin.path) else { throw XCTSkip("fugue-server is not built (cargo build -p fugue-server)") }
        stateDir = URL(fileURLWithPath: "/tmp/fg-ssp-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = bin
        p.arguments = ["--state-dir", stateDir.path, "--http-bind", "none"]
        var env = ProcessInfo.processInfo.environment
        for key in env.keys where key.hasPrefix("FUGUE_") { env.removeValue(forKey: key) }
        env["FUGUE_REMOTES_FILE"] = stateDir.appendingPathComponent("remotes.json").path
        p.environment = env
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        proc = p
        let sock = stateDir.appendingPathComponent("server.sock").path
        XCTAssertTrue(runLoop(until: 8) { FileManager.default.fileExists(atPath: sock) }, "fugue-server did not start")
    }

    /// The Terminal's connection: the runtime's server, followed for `settings.changed`.
    private func connectTerminal() throws -> FugueServerClient {
        let client = FugueServerClient(stateDirectory: stateDir)
        XCTAssertTrue(runLoop(until: 4) { client.tryConnect() })
        XCTAssertTrue(runLoop(until: 4) { client.features != nil })
        clients.append(client)
        guard client.supportsFeishuConfigPatch else { throw XCTSkip("the scratch server predates feishu_config_patch.v1: rebuild it") }
        FugueServerRuntime.shared = client
        FugueServerSettingsEvents.shared.start()
        FugueServerSettingsEvents.shared.attach(client)
        return client
    }

    /// The shared settings (Deck's Settings, the helper's window) on the same server.
    private func sharedSettings() async -> ServerSettingsStore {
        let store = ServerSettingsStore(localServer: LocalFugueServer(stateDirectory: stateDir.path),
                                        options: .init(integrationRoot: stateDir.path))
        stores.append(store)
        await store.start()
        XCTAssertEqual(store.connection, .connected)
        return store
    }

    /// Waits for `condition`: spins the main run loop (the Terminal's reads land on the main
    /// queue) and suspends between spins, so the store's main-actor tasks run too.
    private func eventually(_ what: String, timeout: TimeInterval = 6, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail(what); return }
            _ = runLoop(until: 0.02) { false }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func makeCoordinator(_ edit: (inout FeishuBridgePreferences) -> Void = { _ in }) -> FeishuBridgeCoordinator {
        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: MockFeishuMessaging())
        var prefs = FeishuBridgePreferences(
            enabled: false,
            appID: "cli_test_app",
            appSecret: "sec_terminal",
            targetID: "ou_7d8a6e6df7621556ce0d21922b676706",
            receiveIDType: .openID,
            ownerOpenID: "ou_7d8a6e6df7621556ce0d21922b676706"
        )
        edit(&prefs)
        coordinator.setPreferences(prefs)
        return coordinator
    }

    private func connected() async throws -> (FeishuBridgeCoordinator, FugueServerClient, ServerSettingsStore) {
        let coordinator = makeCoordinator()
        try startServer()
        let terminal = try connectTerminal()
        coordinator.applyLifecycle()
        await eventually("the Terminal handed its settings over") { ((try? terminal.feishuGetConfigObject())?["saved"] as? Bool) == true }
        try? await Task.sleep(nanoseconds: 300_000_000)
        let shared = await sharedSettings()
        return (coordinator, terminal, shared)
    }

    // MARK: Feishu items

    func testReplyingAtTheBottomGoesBothWays() async throws {
        let (coordinator, _, shared) = try await connected()
        XCTAssertFalse(coordinator.preferences.repostFinishedTurnCards)
        await shared.setFeishuBridge("repost_finished_turn_cards", true)
        await eventually("the shared settings' change shows in the Terminal") { coordinator.preferences.repostFinishedTurnCards }

        coordinator.updatePreferences { $0.repostFinishedTurnCards = false }
        await eventually("the Terminal's change shows in the shared settings") {
            shared.feishuConfig?.bridgeBool("repost_finished_turn_cards", default: true) == false
        }
        coordinator.stop()
    }

    /// The settings that are fixed now (skip-permissions, the OAuth keepalive, usage, reply timing,
    /// renaming flat groups, the multi-bot rule): a client from before still writes them. The
    /// server takes the write, and the Terminal neither reads it nor sends anything of them back.
    func testRetiredSettingsWrittenByAnotherClientAreNotTakenAndNotSentBack() async throws {
        let (coordinator, terminal, shared) = try await connected()
        func serverBridge() -> [String: Any] { ((try? terminal.feishuGetConfigObject())?["bridge"] as? [String: Any]) ?? [:] }
        let retired: [String: Any] = [
            "web_terminal_agents_skip_permissions": true, "user_oauth_keepalive_enabled": false, "show_card_usage": false,
            "show_reply_timing": false, "auto_rename_flat_groups": false, "multi_bot_policy": "actAsPrimary",
        ]
        XCTAssertTrue(retired.keys.allSatisfy { serverBridge()[$0] == nil }, "the Terminal handed none of them over")
        await shared.patchFeishu(["bridge": retired.merging(["repost_finished_turn_cards": true]) { $1 }])
        await eventually("the live setting beside them shows in the Terminal") { coordinator.preferences.repostFinishedTurnCards }
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(coordinator.preferences)) as? [String: Any])
        for key in FeishuBridgePreferences.retiredKeys {
            XCTAssertNil(saved[key], "\(key) was taken from the server's copy")
        }

        coordinator.updatePreferences { $0.groupMentionFree = false }
        await eventually("the Terminal's change is on the server") { serverBridge()["group_mention_free"] as? Bool == false }
        XCTAssertEqual(serverBridge()["web_terminal_agents_skip_permissions"] as? Bool, true, "kept as the other client sent it")
        XCTAssertEqual(serverBridge()["user_oauth_keepalive_enabled"] as? Bool, false)
        XCTAssertEqual(serverBridge()["multi_bot_policy"] as? String, "actAsPrimary")
        coordinator.stop()
    }

    func testTheCardFooterScriptGoesBothWays() async throws {
        let (coordinator, _, shared) = try await connected()
        await shared.patchFeishu(["bridge": ["card_footer_extension_command": "~/bin/footer.sh", "card_footer_extension_refresh_seconds": 45]])
        await eventually("the shared settings' script shows in the Terminal") {
            coordinator.preferences.cardFooterExtensionCommand == "~/bin/footer.sh" && coordinator.preferences.cardFooterExtensionRefreshSeconds == 45
        }

        coordinator.updatePreferences { $0.cardFooterExtensionCommand = "~/bin/other.sh" }
        await eventually("the Terminal's script shows in the shared settings") {
            shared.feishuConfig?.bridge["card_footer_extension_command"] as? String == "~/bin/other.sh"
        }
        XCTAssertEqual((shared.feishuConfig?.bridge["card_footer_extension_refresh_seconds"] as? NSNumber)?.intValue, 45)
        coordinator.stop()
    }

    /// A patch from the shared settings and a change in the Terminal made before it heard of it:
    /// both stay (the Terminal sends only its field, merged by the server).
    func testConcurrentChangesFromBothSidesAreBothKept() async throws {
        let (coordinator, terminal, shared) = try await connected()
        await shared.setFeishuBridge("repost_finished_turn_cards", true)
        coordinator.updatePreferences { $0.groupMentionFree = false }
        await eventually("both changes are on the server") {
            let bridge = (try? terminal.feishuGetConfigObject())?["bridge"] as? [String: Any] ?? [:]
            return bridge["group_mention_free"] as? Bool == false && bridge["repost_finished_turn_cards"] as? Bool == true
        }
        await eventually("the shared settings show the Terminal's") { shared.feishuConfig?.bridgeBool("group_mention_free", default: true) == false }
        await eventually("the Terminal shows the shared settings'") { coordinator.preferences.repostFinishedTurnCards }
        coordinator.stop()
    }

    // MARK: Scheduled tasks

    func testScheduleDefaultsGoBothWays() async throws {
        let (coordinator, _, shared) = try await connected()
        await shared.setFeishuSchedulePreference("default_title_template", "🔔 {{name}}")
        await shared.setFeishuSchedulePreference("default_time_zone", "Asia/Singapore")
        await shared.setFeishuSchedulePreference("failure_alert_threshold", 5)
        await eventually("the shared settings' defaults show in the Terminal") {
            coordinator.preferences.scheduleDefaultTitleTemplate == "🔔 {{name}}"
                && coordinator.preferences.scheduleDefaultTimeZone == "Asia/Singapore"
                && coordinator.preferences.scheduleFailureAlertThreshold == 5
        }

        coordinator.updatePreferences { $0.scheduleDefaultTitleTemplate = "⏰ {{name}} {{time}}"; $0.scheduleFailureAlertThreshold = 2 }
        await eventually("the Terminal's defaults show in the shared settings") {
            shared.feishuConfig?.schedule["default_title_template"] as? String == "⏰ {{name}} {{time}}"
                && (shared.feishuConfig?.schedule["failure_alert_threshold"] as? NSNumber)?.intValue == 2
        }
        coordinator.stop()
    }

    func testATasksPreconditionTimeZoneCalendarEffortTitleAndSilentGoBothWays() async throws {
        let (coordinator, _, shared) = try await connected()
        guard coordinator.serverScheduleClient != nil else { throw XCTSkip("the scratch server runs no scheduled tasks") }

        // Added in the shared settings, with every field the Terminal's editor has.
        let model = ScheduleEditorModel(defaultAgent: "claude")
        model.name = "Weekly"
        model.prompt = "Write the report"
        model.cron = "30 17 * * 5"
        model.timeZone = "Asia/Singapore"
        model.calendarID = "cn"
        model.calendarDayType = "workday"
        model.effort = "high"
        model.titleTemplate = "📊 {{name}}"
        model.preconditionEnabled = true
        model.preconditionScript = "echo 1"
        model.silent = true
        let added = await shared.addScheduledTask(model.fields)
        XCTAssertTrue(added, shared.errors[.feishuSchedules] ?? "")
        await eventually("the Terminal lists the task") { coordinator.scheduledTasks.contains { $0.name == "Weekly" } }
        let task = try XCTUnwrap(coordinator.scheduledTasks.first { $0.name == "Weekly" })
        XCTAssertEqual(task.calendarID, "cn")
        XCTAssertEqual(task.effort, "high")
        XCTAssertEqual(task.titleTemplate, "📊 {{name}}")
        XCTAssertEqual(task.precondition?.script, "echo 1")
        XCTAssertTrue(task.silent)
        if case .cron(_, let zone) = task.trigger { XCTAssertEqual(zone, "Asia/Singapore") } else { XCTFail("a cron task") }

        // Edited through the command line of the Terminal: the shared settings show it.
        let client = try XCTUnwrap(coordinator.serverScheduleClient)
        _ = try await FeishuBridgeCoordinator.forwardScheduleControl(
            subcommand: "schedule.update",
            args: ["id": task.id, "effort": "low", "silent": false, "clear_precondition": true, "title_template": "🗓 {{name}}"],
            client: client, bridge: coordinator
        )
        await eventually("the shared settings show the Terminal's edit") {
            let shown = shared.schedules?.tasks.first { $0.id == task.id }
            return shown?.effort == "low" && shown?.silent == false && shown?.precondition == nil && shown?.titleTemplate == "🗓 {{name}}"
        }
        coordinator.stop()
    }

    // MARK: Moving a setting into the server

    /// A bridge setting the server's `bridge` has none of (an older client wrote it): the server
    /// takes the Terminal's once; from then on the server's value wins.
    func testASettingTheServersCopyLacksMovesIntoTheServerOnce() async throws {
        try startServer()
        let other = FugueServerClient(stateDirectory: stateDir)
        XCTAssertTrue(runLoop(until: 4) { other.tryConnect() })
        clients.append(other)
        // The server got its settings from a client that knew nothing of the setting.
        try other.feishuSetConfigObject(["enabled": false, "app_id": "cli_x", "app_secret": "s",
                                         "bridge": ["default_launcher_agent": "codex"]])
        let coordinator = makeCoordinator { $0.repostFinishedTurnCards = true }
        let terminal = try connectTerminal()
        coordinator.reconcileFeishuConfigWithServer(client: terminal)
        await eventually("the Terminal's value went over") {
            ((try? terminal.feishuGetConfigObject())?["bridge"] as? [String: Any])?["repost_finished_turn_cards"] as? Bool == true
        }
        XCTAssertNil(((try? terminal.feishuGetConfigObject())?["bridge"] as? [String: Any])?["web_terminal_agents_skip_permissions"],
                     "a setting that is fixed now does not go over")
        XCTAssertEqual(((try? terminal.feishuGetConfigObject())?["bridge"] as? [String: Any])?["default_launcher_agent"] as? String, "codex",
                       "the server's other settings stay")
        XCTAssertEqual((try? terminal.feishuGetConfigObject())?["app_id"] as? String, "cli_x")

        // Turned off elsewhere; the Terminal connecting again takes the server's value.
        let shared = await sharedSettings()
        await shared.setFeishuBridge("repost_finished_turn_cards", false)
        coordinator.reconcileFeishuConfigWithServer(client: terminal)
        await eventually("the server's value won") { !coordinator.preferences.repostFinishedTurnCards }
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(((try? terminal.feishuGetConfigObject())?["bridge"] as? [String: Any])?["repost_finished_turn_cards"] as? Bool, false)
        coordinator.stop()
    }

    // MARK: The Settings window's hosted pages

    /// The store behind the Terminal's Settings pages and host dialog, on the scratch server.
    private func hostedStore(_ options: ServerSettingsStore.Options? = nil) -> ServerSettingsStore {
        TerminalServerSettings.shared.resetForTesting()
        TerminalServerSettings.shared.serverForTesting = (
            LocalFugueServer(stateDirectory: stateDir.path), options ?? .init(pollInterval: 60, integrationRoot: stateDir.path))
        return TerminalServerSettings.shared.sharedStore()
    }

    private func settingsModel(_ coordinator: FeishuBridgeCoordinator) -> WorkspaceModel {
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false, sessionStore: WorkspaceSessionStore())
        model.feishuBridge = coordinator
        addTeardownBlock { @MainActor in model.closeAll() }
        return model
    }

    /// One store for the Settings window, made by the first page shown and started by it; every
    /// page, a second Settings window and the host dialog use that one. It speaks the Terminal's
    /// language, also when the language changes while Settings is open.
    func testTheSettingsWindowKeepsOneStoreThatFollowsTheLanguage() async throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let coordinator = makeCoordinator()
        defer { coordinator.stop() }
        try startServer()
        _ = try connectTerminal()
        TerminalServerSettings.shared.resetForTesting()
        TerminalServerSettings.shared.serverForTesting = (
            LocalFugueServer(stateDirectory: stateDir.path), .init(pollInterval: 60, integrationRoot: stateDir.path))
        XCTAssertNil(TerminalServerSettings.shared.store, "no store before a page asks for it")

        let model = settingsModel(coordinator)
        let navigation = SettingsNavigation()
        navigation.open(.terminal)
        let host = ParityRender.Host(AnyView(WorkspaceSettingsView(model: model, navigation: navigation)), size: NSSize(width: 525, height: 900), dark: false)
        defer { host.close() }
        try ParityRender.requireOffscreen()
        _ = runLoop(until: 0.3) { false }
        XCTAssertEqual(TerminalServerSettings.shared.storesMade, 0, "a page of the Terminal's own makes no store")

        navigation.open(.remoteHosts)
        await eventually("the first shared page made the store and started it") { TerminalServerSettings.shared.store?.hasReadEverything == true }
        let store = try XCTUnwrap(TerminalServerSettings.shared.store)
        XCTAssertEqual(store.connection, .connected)
        for page in [SettingsPage.integrations, .schedules, .interface, .remoteHosts, .integrations] {
            navigation.open(page)
            _ = runLoop(until: 0.2) { false }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        // Another window's Settings and the Add Remote Host dialog.
        let second = SettingsNavigation()
        second.open(.schedules)
        let other = ParityRender.Host(AnyView(WorkspaceSettingsView(model: model, navigation: second)), size: NSSize(width: 525, height: 600), dark: false)
        defer { other.close() }
        var panel: NSPanel?
        AddRemoteHostWindowController.shared.show = { shown, _ in panel = shown }
        AddRemoteHostWindowController.shared.present()
        defer { AddRemoteHostWindowController.shared.dismiss() }
        _ = runLoop(until: 0.3) { false }
        XCTAssertNotNil(panel, "the dialog was made")
        XCTAssertEqual(TerminalServerSettings.shared.storesMade, 1)
        XCTAssertTrue(TerminalServerSettings.shared.store === store)
        XCTAssertEqual(store.connection, .connected)

        // The language: the Terminal's, now and after a change made while Settings is open.
        XCTAssertEqual(ServerSettingsLocalization.language, .english)
        navigation.open(.remoteHosts)
        await eventually("the page shows its Add Remote Host… button") { host.identifiers().contains("fugue-remote-hosts-add") }
        model.language = .simplifiedChinese
        Localization.shared.set(.simplifiedChinese)
        XCTAssertEqual(ServerSettingsLocalization.language, .simplifiedChinese)
        XCTAssertEqual(SL("Configured Hosts"), L("Configured Hosts"), "the shared pages word it as the Terminal does")
        XCTAssertNotEqual(SL("Configured Hosts"), "Configured Hosts")
        model.language = .english
        Localization.shared.set(.english)
        XCTAssertEqual(ServerSettingsLocalization.language, .english)
        XCTAssertEqual(TerminalServerSettings.shared.storesMade, 1)
    }

    /// A launch without Fugue Server (a Debug or test launch on local terminals): the three pages
    /// say so, and no store is made.
    func testWithoutAServerThePagesSayTheyNeedOne() async throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        guard FugueServerRuntime.allowsLocalPTY else { throw XCTSkip("this build always runs on a server") }
        FugueServerRuntime.shared = nil
        TerminalServerSettings.shared.resetForTesting()
        XCTAssertFalse(TerminalServerSettings.shared.runsOnServer)
        let model = settingsModel(makeCoordinator())
        for page in [SettingsPage.integrations, .schedules, .remoteHosts] {
            let navigation = SettingsNavigation()
            navigation.open(page)
            let host = ParityRender.Host(AnyView(WorkspaceSettingsView(model: model, navigation: navigation)), size: NSSize(width: 525, height: 400), dark: false)
            defer { host.close() }
            try ParityRender.requireOffscreen()
            await eventually("\(page) says it needs Fugue Server") { host.identifiers().contains(TerminalHostedServerSettingsPage.noServerIdentifier) }
        }
        XCTAssertEqual(TerminalServerSettings.shared.storesMade, 0)
        XCTAssertEqual(Localization.shared.chinese["These settings are kept by Fugue Server, and this launch runs without it."],
                       "这些设置由 Fugue Server 保存，而本次启动未通过它运行。")
    }

    /// A schedule default saved on the hosted page reaches the preferences the rest of the
    /// Terminal reads (the title previews, the `/schedule` commands): the page's store writes
    /// the server (`feishu.update_config`), the server announces `settings.changed` (`feishu`),
    /// `FugueServerSettingsEvents` hands it to `FeishuBridgeCoordinator.serverSettingsDidChange`,
    /// which reads the server's copy into `preferences`. The Web Shell's switch the same way.
    func testAChangeOnTheHostedPageReachesTheTerminalsPreferences() async throws {
        let coordinator = makeCoordinator()
        try startServer()
        let terminal = try connectTerminal()
        coordinator.applyLifecycle()
        await eventually("the Terminal handed its settings over") { ((try? terminal.feishuGetConfigObject())?["saved"] as? Bool) == true }
        try? await Task.sleep(nanoseconds: 300_000_000)
        let store = hostedStore()
        await store.start()
        XCTAssertEqual(store.connection, .connected)
        XCTAssertNotEqual(coordinator.preferences.scheduleDefaultTitleTemplate, "🔔 {{name}} {{week}}")

        await store.setFeishuSchedulePreference("default_title_template", "🔔 {{name}} {{week}}")
        await store.setFeishuSchedulePreference("default_time_zone", "Asia/Singapore")
        await eventually("the page's defaults show in the Terminal's preferences") {
            coordinator.preferences.scheduleDefaultTitleTemplate == "🔔 {{name}} {{week}}" && coordinator.preferences.scheduleDefaultTimeZone == "Asia/Singapore"
        }
        // What the title preview under the page's field draws is rendered by the Terminal from
        // the template and time zone the page hands it; a task's own preview falls back to these.
        if case .preview(let title, _) = FeishuScheduleDisplayHelpers.defaultTitleTemplatePreview(
            rawTemplate: coordinator.preferences.scheduleDefaultTitleTemplate, defaultTimeZoneID: coordinator.preferences.scheduleDefaultTimeZone) {
            XCTAssertTrue(title.hasPrefix("🔔 "), title)
        } else {
            XCTFail("the default title template the page saved does not render")
        }

        XCTAssertFalse(coordinator.preferences.webShellEnabled)
        _ = await store.setWebShellEnabled(true)
        await eventually("the page's Web Shell switch shows in the Terminal") { coordinator.preferences.webShellEnabled }
        coordinator.stop()
    }

    /// The hosted page's Coding Agents switch installs where the app's own controller
    /// (onboarding, the Fugue menu, the debug control) installs and reads: the controller shows
    /// what the page did without being asked, and the page shows what the controller did.
    func testAgentsSwitchedOnTheHostedPageAreTheOnesTheAppsControllerReads() async throws {
        try startServer()
        let terminal = try connectTerminal()
        guard terminal.supportsAgentLaunch else { throw XCTSkip("the server does not install integrations") }
        let home = stateDir.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        let context = AgentIntegrationContext(root: home, project: false, cli: URL(fileURLWithPath: "/Applications/Fugue.app/Contents/Resources/bin/fugue"))
        let controller = AgentIntegrationController(context, server: { terminal })
        await eventually("the controller's first status") { !controller.busy }
        XCTAssertFalse(controller.enabled)

        var options = TerminalServerSettings.storeOptions(agents: context)
        XCTAssertEqual(options.integrationRoot, home.path)
        XCTAssertEqual(options.integrationCLIPath, context.cli.path)
        XCTAssertEqual(options.integrationProject, false)
        options.botAvatarPath = nil
        let store = hostedStore(options)
        await store.start()
        XCTAssertEqual(store.integrations?.enabled, false)

        let installed = await store.setAgentIntegrations(install: true)
        XCTAssertTrue(installed, store.errors[.agentIntegrations] ?? "")
        await eventually("the app's controller shows the page's install") { controller.enabled && !controller.busy }
        XCTAssertEqual(controller.report.harnesses.first { $0.detected }?.detected, true, "the page installed into the controller's home")
        XCTAssertEqual(store.integrations?.enabled, true)

        controller.setEnabled(false)
        await eventually("the page shows the controller's uninstall") { store.integrations?.enabled == false }
    }

    func testThePatchHoldsOnlyTheFieldsChangedHere() {
        let base: [String: Any] = ["enabled": true, "language": "en", "web_terminal_relay_host": "a",
                                   "bridge": ["a": 1, "b": 2], "schedule": ["default_time_zone": "Asia/Shanghai", "max_run_hours": 4]]
        let mine: [String: Any] = ["enabled": true, "web_terminal_relay_host": "b",
                                   "bridge": ["a": 1, "b": 3], "schedule": ["max_run_hours": 4]]
        let patch = FeishuBridgeCoordinator.feishuConfigPatch(base: base, mine: mine)
        XCTAssertEqual(patch as NSDictionary, [
            "language": NSNull(),
            "bridge": ["b": 3],
            "schedule": ["default_time_zone": NSNull()],
        ] as NSDictionary)
    }
}
