import AppKit
import Foundation
import FugueCodingAgents
import FugueConfigurationValue
import FugueControlProtocol
import XCTest
@testable import Fugue
import FugueTestDefaults

final class FeishuScheduleWorkspaceTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        if ProcessInfo.processInfo.environment["FUGUE_BACKGROUND_FIXTURE"] == "1" {
            _ = NSApplication.shared.setActivationPolicy(.prohibited)
        }
        Localization.shared.set(.english)
        suiteName = TestDefaults.name("local.fugue.schedule-workspace-p15.\(UUID().uuidString)")
        defaults = TestDefaults.suite(suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-schedule-p15-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        let drained = expectation(description: "PTY fixtures reaped")
        PTYShutdown.shared.whenFinished { drained.fulfill() }
        wait(for: [drained], timeout: 5)
        Localization.shared.set(.english)
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func basePrefs(
        ownerOpenID: String = "ou_owner_p15",
        useDedicatedWorkspace: Bool = false,
        workspaceName: String = FeishuBridgePreferences.defaultScheduleWorkspaceName
    ) -> FeishuBridgePreferences {
        var prefs = FeishuBridgePreferences.standard
        prefs.enabled = true
        prefs.appID = "cli_p15"
        prefs.appSecret = "sec_p15"
        prefs.ownerOpenID = ownerOpenID
        prefs.targetID = ownerOpenID
        prefs.receiveIDType = .openID
        prefs.allowInboundControl = true
        prefs.scheduleUseDedicatedWorkspace = useDedicatedWorkspace
        prefs.scheduleWorkspaceName = workspaceName
        return prefs
    }

    @MainActor
    private func makeSession(
        name: String,
        store: WorkspaceSessionStore,
        startShell: Bool = false
    ) -> WorkspaceModel {
        let model = WorkspaceModel(
            cwd: tempDir.path,
            defaults: defaults,
            startShell: startShell,
            sessionStore: store
        )
        _ = try? model.setWorkspaceName(name)
        return model
    }

    @MainActor
    private func spawnIdlePane(in model: WorkspaceModel, cwd: String, label: String?, focus: Bool) -> TerminalPane? {
        model.newTab(
            cwd: cwd,
            command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]),
            label: label,
            focus: focus
        )
    }

    @MainActor
    private func makeCoordinator(
        prefs: FeishuBridgePreferences,
        modelsProvider: @escaping () -> [WorkspaceModel]
    ) -> (coordinator: FeishuBridgeCoordinator, mock: MockFeishuMessaging) {
        let mock = MockFeishuMessaging()
        mock.identityToReturn = FeishuBotIdentity(
            botName: "Fugue",
            avatarURL: nil,
            chatName: nil,
            chatMode: "p2p",
            botOpenID: "ou_bot_p15"
        )
        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mock,
            modelsProvider: modelsProvider
        )
        coordinator.botDisplayName = "Fugue"
        coordinator.botOpenID = "ou_bot_p15"
        coordinator.terminalCaptureProvider = { _ in "Ready" }
        coordinator.shellReadinessProbe = { _ in true }
        coordinator.shellReadinessSettleDelay = 0
        coordinator.textDeliveryObserver = { _, _, _ in }
        coordinator.setPreferences(prefs)
        coordinator.scheduleEngine.calendarFileURL = nil
        return (coordinator, mock)
    }

    private func makeLaunchTask(
        id: String = "task-p15",
        name: String = "Morning Digest",
        silent: Bool = false
    ) -> FeishuScheduledTask {
        FeishuScheduledTask(
            id: id,
            name: name,
            state: .active,
            trigger: .cron(expression: "0 9 * * *", timeZoneID: "Asia/Shanghai"),
            agent: .claude,
            workingDirectory: tempDir.path,
            prompt: "Summarize updates",
            target: .direct,
            deliveryMode: .launchAgent,
            silent: silent
        )
    }

    // MARK: - 1. Preferences Defaults, Normalization, Validation & Legacy JSON Compatibility

    func testPreferencesDefaultsNormalizationLengthLimitAndLegacyJSONCompatibility() throws {
        // Default values in English
        Localization.shared.set(.english)
        let englishDefaults = FeishuBridgePreferences.standard
        XCTAssertFalse(englishDefaults.scheduleUseDedicatedWorkspace)
        XCTAssertEqual(englishDefaults.scheduleWorkspaceName, "Scheduled Tasks")

        // Default values in Simplified Chinese
        Localization.shared.set(.simplifiedChinese)
        let chineseDefaults = FeishuBridgePreferences.standard
        XCTAssertFalse(chineseDefaults.scheduleUseDedicatedWorkspace)
        XCTAssertEqual(chineseDefaults.scheduleWorkspaceName, "定时任务")

        // Blank / whitespace-only names fall back to localized default
        let blankChinese = FeishuBridgePreferences(scheduleUseDedicatedWorkspace: true, scheduleWorkspaceName: "   \t\n  ")
        XCTAssertEqual(blankChinese.scheduleWorkspaceName, "定时任务")
        XCTAssertEqual(try FeishuBridgePreferences.validateScheduleWorkspaceName("   "), "定时任务")

        Localization.shared.set(.english)
        let blankEnglish = FeishuBridgePreferences(scheduleUseDedicatedWorkspace: true, scheduleWorkspaceName: "")
        XCTAssertEqual(blankEnglish.scheduleWorkspaceName, "Scheduled Tasks")
        XCTAssertEqual(try FeishuBridgePreferences.validateScheduleWorkspaceName(""), "Scheduled Tasks")

        // Length limit (<= 60 characters) & control character validation
        let exact60 = String(repeating: "a", count: 60)
        XCTAssertEqual(try FeishuBridgePreferences.validateScheduleWorkspaceName(exact60), exact60)

        let tooLong61 = String(repeating: "b", count: 61)
        XCTAssertThrowsError(try FeishuBridgePreferences.validateScheduleWorkspaceName(tooLong61)) { err in
            XCTAssertEqual(err as? FeishuScheduleWorkspaceError, .nameTooLong(maxLength: 60))
        }
        // Non-throwing init/decoder normalization truncates overlong values safely to <= 60 chars
        let normalizedOverlong = FeishuBridgePreferences(scheduleWorkspaceName: tooLong61)
        XCTAssertEqual(normalizedOverlong.scheduleWorkspaceName.count, 60)

        XCTAssertThrowsError(try FeishuBridgePreferences.validateScheduleWorkspaceName("Bad\u{0007}Name")) { err in
            XCTAssertEqual(err as? FeishuScheduleWorkspaceError, .containsControlCharacters)
        }

        // Legacy JSON missing both new keys decodes cleanly with defaults
        var raw = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(FeishuBridgePreferences.standard)) as? [String: Any]
        )
        raw.removeValue(forKey: "scheduleUseDedicatedWorkspace")
        raw.removeValue(forKey: "scheduleWorkspaceName")
        let legacyData = try JSONSerialization.data(withJSONObject: raw)

        Localization.shared.set(.english)
        let decodedLegacyEN = try JSONDecoder().decode(FeishuBridgePreferences.self, from: legacyData)
        XCTAssertFalse(decodedLegacyEN.scheduleUseDedicatedWorkspace)
        XCTAssertEqual(decodedLegacyEN.scheduleWorkspaceName, "Scheduled Tasks")

        Localization.shared.set(.simplifiedChinese)
        let decodedLegacyZH = try JSONDecoder().decode(FeishuBridgePreferences.self, from: legacyData)
        XCTAssertFalse(decodedLegacyZH.scheduleUseDedicatedWorkspace)
        XCTAssertEqual(decodedLegacyZH.scheduleWorkspaceName, "定时任务")

        // JSON with blank scheduleWorkspaceName also falls back to default
        raw["scheduleUseDedicatedWorkspace"] = true
        raw["scheduleWorkspaceName"] = "   "
        let blankJSON = try JSONSerialization.data(withJSONObject: raw)
        let decodedBlank = try JSONDecoder().decode(FeishuBridgePreferences.self, from: blankJSON)
        XCTAssertTrue(decodedBlank.scheduleUseDedicatedWorkspace)
        XCTAssertEqual(decodedBlank.scheduleWorkspaceName, "定时任务")

        // Round-trip save & load in UserDefaults
        Localization.shared.set(.english)
        var configured = FeishuBridgePreferences.standard
        configured.scheduleUseDedicatedWorkspace = true
        configured.scheduleWorkspaceName = "Nightly Ops"
        configured.save(defaults, postNotification: false)

        let loaded = FeishuBridgePreferences.load(defaults)
        XCTAssertTrue(loaded.scheduleUseDedicatedWorkspace)
        XCTAssertEqual(loaded.scheduleWorkspaceName, "Nightly Ops")
        XCTAssertEqual(loaded.json["scheduleUseDedicatedWorkspace"] as? Bool, true)
        XCTAssertEqual(loaded.json["scheduleWorkspaceName"] as? String, "Nightly Ops")
    }

    // MARK: - 2. Dedicated Workspace Toggle OFF Preserves Legacy First-Session Behavior

    @MainActor
    func testDedicatedWorkspaceOffUsesFirstOpenSessionUnchanged() async throws {
        let store = WorkspaceSessionStore()
        let first = makeSession(name: "User Main", store: store)
        let second = makeSession(name: "Scheduled Tasks", store: store)
        defer { first.closeAll(); second.closeAll() }

        let initialTab = try XCTUnwrap(spawnIdlePane(in: first, cwd: tempDir.path, label: "Working", focus: true))
        let initialTabID = try XCTUnwrap(first.tabs.first(where: { $0.paneIDs.contains(initialTab.id) })?.id)
        XCTAssertEqual(first.selectedTab, initialTabID)

        let prefs = basePrefs(useDedicatedWorkspace: false, workspaceName: "Scheduled Tasks")
        let (coordinator, _) = makeCoordinator(prefs: prefs, modelsProvider: { store.sessions })
        defer { coordinator.stop() }

        var spawnCalls: [(sessionID: UUID, focus: Bool)] = []
        coordinator.paneSpawnerWithFocus = { ws, cwd, label, focus in
            spawnCalls.append((ws.controlID, focus))
            return self.spawnIdlePane(in: ws, cwd: cwd, label: label, focus: focus)
        }

        let result = await coordinator.dispatchScheduledTask(
            makeLaunchTask(name: "Legacy Task"),
            triggerKind: .manual,
            calendarCheck: nil
        )
        XCTAssertEqual(result.outcome, .dispatched)
        XCTAssertEqual(spawnCalls.count, 1)
        XCTAssertEqual(spawnCalls.first?.sessionID, first.controlID, "Toggle OFF must keep targeting first open session")
        XCTAssertEqual(spawnCalls.first?.focus, true, "Toggle OFF must preserve legacy focus=true behavior")
        XCTAssertNil(coordinator.scheduleDedicatedWorkspaceID, "Toggle OFF must not remember a dedicated workspace ID")
        XCTAssertEqual(second.tabs.count, 0)
    }

    // MARK: - 3. Dedicated Workspace Toggle ON: ① Remembered Open ② Match By Name ③ Create & Reuse Initial Pane

    @MainActor
    func testDedicatedWorkspaceResolutionLifecycleRememberedByNameAndCreateNew() async throws {
        let store = WorkspaceSessionStore()
        let userSession = makeSession(name: "User Main", store: store)
        defer { for s in Array(store.sessions) { s.closeAll() } }

        let userTabPane = try XCTUnwrap(spawnIdlePane(in: userSession, cwd: tempDir.path, label: "Editor", focus: true))
        let userTabID = try XCTUnwrap(userSession.tabs.first(where: { $0.paneIDs.contains(userTabPane.id) })?.id)

        let prefs = basePrefs(useDedicatedWorkspace: true, workspaceName: "Cron Jobs")
        let (coordinator, _) = makeCoordinator(prefs: prefs, modelsProvider: { store.sessions })
        defer { coordinator.stop() }

        var spawnFocusArgs: [(sessionID: UUID, focus: Bool)] = []
        coordinator.paneSpawnerWithFocus = { ws, cwd, label, focus in
            spawnFocusArgs.append((ws.controlID, focus))
            return self.spawnIdlePane(in: ws, cwd: cwd, label: label, focus: focus)
        }

        var backgroundCreateCalls: [(dir: String, name: String?)] = []
        coordinator.backgroundSessionCreator = { dir, name in
            backgroundCreateCalls.append((dir, name))
            let created = self.makeSession(name: name ?? "Untitled", store: store, startShell: false)
            // Simulate a newly created session that comes with one initial blank shell pane.
            _ = self.spawnIdlePane(in: created, cwd: dir, label: nil, focus: true)
            return created
        }

        // Case ③: Neither remembered ID nor matching name exists -> creates new session, names it, remembers ID,
        // and reuses its initial blank pane directly (no extra blank shell tab left behind).
        let resCreate = await coordinator.dispatchScheduledTask(
            makeLaunchTask(id: "t1", name: "Daily Report"),
            triggerKind: .scheduled,
            calendarCheck: nil
        )
        XCTAssertEqual(resCreate.outcome, .dispatched)
        XCTAssertEqual(backgroundCreateCalls.count, 1)
        XCTAssertEqual(backgroundCreateCalls.first?.name, "Cron Jobs")

        let createdID = try XCTUnwrap(coordinator.scheduleDedicatedWorkspaceID)
        XCTAssertEqual(
            defaults.string(forKey: FeishuBridgeCoordinator.scheduleDedicatedWorkspaceIDDefaultsKey),
            createdID.uuidString,
            "Dedicated workspace ID must be persisted in UserDefaults"
        )
        let createdSession = try XCTUnwrap(store.session(for: createdID))
        XCTAssertEqual(createdSession.workspaceName, "Cron Jobs")
        XCTAssertEqual(createdSession.tabs.count, 1, "Initial pane must be reused directly without leaving a spare blank tab")
        XCTAssertEqual(createdSession.tabs[0].label, "⏰ Daily Report")
        XCTAssertEqual(createdSession.focusedPane?.id, resCreate.paneID)
        XCTAssertEqual(spawnFocusArgs.count, 0, "Initial pane reuse should not call spawnPaneInNewTab")
        XCTAssertEqual(userSession.tabs.count, 1, "User's session must stay untouched")
        XCTAssertEqual(userSession.selectedTab, userTabID)

        // Verify a fresh coordinator reading the same UserDefaults remembers the persisted ID!
        let (restartedCoordinator, _) = makeCoordinator(prefs: prefs, modelsProvider: { store.sessions })
        defer { restartedCoordinator.stop() }
        XCTAssertEqual(restartedCoordinator.scheduleDedicatedWorkspaceID, createdID)

        // Case ①: Remembered session is still open (even if user manually renamed it in Fugue) -> reuse it with focus=false!
        _ = try createdSession.setWorkspaceName("Manually Renamed")
        let firstTabInDedicated = createdSession.selectedTab
        let resReuseRemembered = await coordinator.dispatchScheduledTask(
            makeLaunchTask(id: "t2", name: "Silent Check", silent: true),
            triggerKind: .scheduled,
            calendarCheck: nil
        )
        XCTAssertEqual(resReuseRemembered.outcome, .dispatched)
        XCTAssertEqual(backgroundCreateCalls.count, 1, "Must not create another session when remembered session is open")
        XCTAssertEqual(spawnFocusArgs.count, 1)
        XCTAssertEqual(spawnFocusArgs.last?.sessionID, createdID)
        XCTAssertEqual(spawnFocusArgs.last?.focus, false, "Spawning a tab in dedicated workspace must pass focus=false")
        XCTAssertEqual(createdSession.tabs.count, 2)
        XCTAssertEqual(createdSession.tabs[1].label, "⏰ Silent Check")
        XCTAssertEqual(
            createdSession.selectedTab,
            firstTabInDedicated,
            "Spawning with focus=false must NOT switch the active tab inside the dedicated workspace"
        )

        // Case ②: Remembered session is closed -> find another open session whose label == scheduleWorkspaceName, use & remember it!
        createdSession.closeAll()
        XCTAssertTrue(createdSession.isClosed)
        let statusAfterClose = coordinator.scheduleDedicatedWorkspaceStatus()
        XCTAssertEqual(statusAfterClose.rememberedID, createdID)
        XCTAssertFalse(statusAfterClose.isOpen)

        let namedSession = makeSession(name: "Cron Jobs", store: store)
        let existingNamedTabPane = try XCTUnwrap(spawnIdlePane(in: namedSession, cwd: tempDir.path, label: "Existing", focus: true))
        let existingNamedTabID = try XCTUnwrap(namedSession.tabs.first(where: { $0.paneIDs.contains(existingNamedTabPane.id) })?.id)

        let resReuseByName = await coordinator.dispatchScheduledTask(
            makeLaunchTask(id: "t3", name: "Nightly Audit"),
            triggerKind: .manual,
            calendarCheck: nil
        )
        XCTAssertEqual(resReuseByName.outcome, .dispatched)
        XCTAssertEqual(backgroundCreateCalls.count, 1, "Must adopt matching named session instead of creating a new one")
        XCTAssertEqual(coordinator.scheduleDedicatedWorkspaceID, namedSession.controlID)
        XCTAssertEqual(
            defaults.string(forKey: FeishuBridgeCoordinator.scheduleDedicatedWorkspaceIDDefaultsKey),
            namedSession.controlID.uuidString
        )
        XCTAssertEqual(spawnFocusArgs.last?.sessionID, namedSession.controlID)
        XCTAssertEqual(spawnFocusArgs.last?.focus, false)
        XCTAssertEqual(namedSession.tabs.count, 2)
        XCTAssertEqual(namedSession.tabs[1].label, "⏰ Nightly Audit")
        XCTAssertEqual(namedSession.selectedTab, existingNamedTabID, "Active tab in adopted session must not switch")
    }

    // MARK: - 4. Rename Synchronization & Blank Fallback

    @MainActor
    func testUpdatingWorkspaceNameRenamesOpenDedicatedSessionAndBlankFallsBackToDefault() async throws {
        defaults.set(AppLanguage.simplifiedChinese.rawValue, forKey: AppLanguage.defaultsKey)
        Localization.shared.set(.simplifiedChinese)
        let store = WorkspaceSessionStore()
        let dedicated = makeSession(name: "定时任务", store: store)
        defer { dedicated.closeAll() }

        let prefs = basePrefs(useDedicatedWorkspace: true, workspaceName: "定时任务")
        let (coordinator, _) = makeCoordinator(prefs: prefs, modelsProvider: { store.sessions })
        defer { coordinator.stop() }
        coordinator.rememberDedicatedScheduleWorkspaceID(dedicated.controlID)

        // Rename via updateScheduleDefaults -> open dedicated session is renamed immediately
        try coordinator.updateScheduleDefaults(workspaceName: "AI 巡检")
        XCTAssertEqual(coordinator.preferences.scheduleWorkspaceName, "AI 巡检")
        XCTAssertEqual(dedicated.workspaceName, "AI 巡检")

        // Setting blank / whitespace name falls back to localized default ("定时任务") and renames open session
        try coordinator.updateScheduleDefaults(workspaceName: "   ")
        XCTAssertEqual(coordinator.preferences.scheduleWorkspaceName, "定时任务")
        XCTAssertEqual(dedicated.workspaceName, "定时任务")

        // Updating via setPreferences also syncs live session name
        var updated = coordinator.preferences
        updated.scheduleWorkspaceName = "Nightly Runners"
        coordinator.setPreferences(updated)
        XCTAssertEqual(dedicated.workspaceName, "Nightly Runners")

        // Validation rejects > 60 characters and leaves session name untouched
        XCTAssertThrowsError(try coordinator.updateScheduleDefaults(workspaceName: String(repeating: "x", count: 61)))
        XCTAssertEqual(coordinator.preferences.scheduleWorkspaceName, "Nightly Runners")
        XCTAssertEqual(dedicated.workspaceName, "Nightly Runners")

        // Closing the dedicated session and renaming afterwards does not throw
        dedicated.closeAll()
        try coordinator.updateScheduleDefaults(workspaceName: "After Close")
        XCTAssertEqual(coordinator.preferences.scheduleWorkspaceName, "After Close")
    }

    // MARK: - 5. Non-Focus-Stealing Creation via Real WorkspaceModel & AppDelegate

    @MainActor
    func testBackgroundSessionCreationDoesNotStealActiveSessionOrFocus() async throws {
        // Part A: Real WorkspaceModel.createSession(select: false) via coordinator fallback (no backgroundSessionCreator)
        let store = WorkspaceSessionStore()
        let anchor = makeSession(name: "Active Work", store: store, startShell: false)
        defer { for s in Array(store.sessions) { s.closeAll() } }

        let anchorPane = try XCTUnwrap(spawnIdlePane(in: anchor, cwd: tempDir.path, label: "Main Tab", focus: true))
        let anchorTabID = try XCTUnwrap(anchor.tabs.first(where: { $0.paneIDs.contains(anchorPane.id) })?.id)

        let prefs = basePrefs(useDedicatedWorkspace: true, workspaceName: "Background Sched")
        let (coordinator, _) = makeCoordinator(prefs: prefs, modelsProvider: { store.sessions })
        defer { coordinator.stop() }
        // Only override paneSpawnerWithFocus so newly created startShell=false session spawns a safe idle pane.
        var recordedFocus: [Bool] = []
        coordinator.paneSpawnerWithFocus = { ws, cwd, label, focus in
            recordedFocus.append(focus)
            return self.spawnIdlePane(in: ws, cwd: cwd, label: label, focus: focus)
        }

        let dispatchResult = await coordinator.dispatchScheduledTask(
            makeLaunchTask(name: "Silent Ping", silent: true),
            triggerKind: .scheduled,
            calendarCheck: nil
        )
        XCTAssertEqual(dispatchResult.outcome, .dispatched)
        XCTAssertEqual(recordedFocus, [false])
        XCTAssertEqual(store.sessions.count, 2)
        let createdID = try XCTUnwrap(coordinator.scheduleDedicatedWorkspaceID)
        XCTAssertNotEqual(createdID, anchor.controlID)
        XCTAssertEqual(store.session(for: createdID)?.workspaceName, "Background Sched")
        XCTAssertEqual(anchor.selectedTab, anchorTabID)
        XCTAssertEqual(anchor.tabs.count, 1)

        // Part B: AppDelegate.prepareFeishuBridge().backgroundSessionCreator keeps existing window's active session intact
        // and creates a non-key window when no window exists.
        let delegate = AppDelegate()
        delegate.preferencesOverride = defaults
        #if DEBUG
        delegate.debugExecutionMode = .background
        #endif
        defer { for window in Array(delegate.windows) { window.close() } }

        delegate.prepareFeishuBridge(start: false)
        let appBridge = try XCTUnwrap(delegate.feishuBridge)
        let bgCreator = try XCTUnwrap(appBridge.backgroundSessionCreator)

        // With an open window, backgroundSessionCreator adds a session in that window's store without switching window.model.
        let hostWindow = delegate.createWorkspaceWindow(directory: tempDir.path, workspaceName: "User Window", focus: false)!
        XCTAssertFalse(hostWindow.isKeyWindow)
        let hostInitialModel = hostWindow.model
        let bgSession = try XCTUnwrap(bgCreator(tempDir.path, "Scheduled Tasks"))
        XCTAssertEqual(delegate.windows.count, 1, "Must add session into existing window rather than opening a second window")
        XCTAssertTrue(hostWindow.model === hostInitialModel, "Host window must stay on user's active session")
        XCTAssertEqual(bgSession.workspaceName, "Scheduled Tasks")
        XCTAssertNil(bgSession.window, "Background session must not attach/steal the host window")
        XCTAssertEqual(hostWindow.model.sessionStore.sessions.count, 2)

        // When no windows exist, backgroundSessionCreator creates a non-key WorkspaceWindow with the requested name.
        hostWindow.close()
        XCTAssertTrue(delegate.windows.isEmpty)
        let fallbackSession = try XCTUnwrap(bgCreator(tempDir.path, "No-Window Sched"))
        XCTAssertEqual(delegate.windows.count, 1)
        XCTAssertEqual(fallbackSession.workspaceName, "No-Window Sched")
        XCTAssertFalse(delegate.windows[0].isKeyWindow)
        if ProcessInfo.processInfo.environment["FUGUE_BACKGROUND_FIXTURE"] == "1" {
            XCTAssertFalse(NSApp.isActive)
        }
    }

    // MARK: - 6. CLI Parsing, LocalControl Round-Trip, Formatter Output & Settings Draft

    @MainActor
    func testCLIDefaultsDedicatedWorkspaceParsingLocalControlFormattingAndSettingsDraft() async throws {
        // CLI parser: valid combinations
        let parsedOn = try ControlCLIParser.parse(
            ["feishu", "schedule", "defaults", "--dedicated-workspace", "on", "--workspace-name", "Cron Hub"],
            environment: [:]
        )
        XCTAssertEqual(parsedOn.request.action, "schedule.defaults")
        XCTAssertEqual(parsedOn.request.args?["dedicated_workspace"], .bool(true))
        XCTAssertEqual(parsedOn.request.args?["workspace_name"], .string("Cron Hub"))

        let parsedOffBlank = try ControlCLIParser.parse(
            ["feishu", "schedule", "defaults", "--dedicated-workspace=off", "--workspace-name", "   "],
            environment: [:]
        )
        XCTAssertEqual(parsedOffBlank.request.args?["dedicated_workspace"], .bool(false))
        XCTAssertEqual(parsedOffBlank.request.args?["workspace_name"], .string(""))

        // CLI parser: invalid values & wrong subcommands rejected
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "schedule", "defaults", "--dedicated-workspace", "maybe"],
            environment: [:]
        ))
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "schedule", "defaults", "--workspace-name", String(repeating: "z", count: 61)],
            environment: [:]
        ))
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "schedule", "defaults", "--workspace-name", "bad\u{0000}name"],
            environment: [:]
        ))
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "schedule", "add", "--cron", "0 9 * * *", "--dedicated-workspace", "on", "--prompt", "hi"],
            environment: [:]
        ))
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "schedule", "update", "Task1", "--workspace-name", "Cron"],
            environment: [:]
        ))

        // End-to-end CLI -> LocalControl -> Formatter
        let store = WorkspaceSessionStore()
        let dedicated = makeSession(name: "Cron Hub", store: store)
        defer { dedicated.closeAll() }

        let (coordinator, _) = makeCoordinator(prefs: basePrefs(), modelsProvider: { store.sessions })
        defer { coordinator.stop() }

        func invoke(_ cliArgs: [String]) async throws -> [String: Any] {
            let inv = try ControlCLIParser.parse(cliArgs, environment: [:])
            let sub = try XCTUnwrap(inv.request.action)
            let rawArgs = (inv.request.args ?? [:]).mapValues(\.jsonObjectValue)
            let handler = try LocalControlRouter.dispatchFeishuControl(subcommand: sub, args: rawArgs, bridge: coordinator)
            return try await handler()
        }

        // Initial defaults: dedicated off, no remembered session
        let initResp = try await invoke(["feishu", "schedule", "defaults"])
        let initDefaults = try XCTUnwrap(initResp["defaults"] as? [String: Any])
        XCTAssertEqual(initDefaults["dedicated_workspace"] as? Bool, false)
        XCTAssertEqual(initDefaults["workspace_name"] as? String, "Scheduled Tasks")
        XCTAssertTrue(initDefaults["dedicated_workspace_id"] is NSNull)
        XCTAssertEqual(initDefaults["dedicated_workspace_open"] as? Bool, false)

        let initText = ControlCLIFormatter.formatFeishu(initResp, subcommand: "schedule.defaults")
        XCTAssertTrue(initText.contains("Dedicated Workspace: off"), initText)
        XCTAssertTrue(initText.contains("Workspace Name: Scheduled Tasks"), initText)
        XCTAssertTrue(initText.contains("Dedicated Workspace Session: none"), initText)

        // Enable dedicated workspace & rename via CLI while remembered session is open
        coordinator.rememberDedicatedScheduleWorkspaceID(dedicated.controlID)
        let updatedResp = try await invoke([
            "feishu", "schedule", "defaults",
            "--dedicated-workspace", "on",
            "--workspace-name", "Ops Automation"
        ])
        let updatedDefaults = try XCTUnwrap(updatedResp["defaults"] as? [String: Any])
        let expectedSessionID = "session:" + dedicated.controlID.uuidString
        XCTAssertEqual(updatedDefaults["dedicated_workspace"] as? Bool, true)
        XCTAssertEqual(updatedDefaults["workspace_name"] as? String, "Ops Automation")
        XCTAssertEqual(updatedDefaults["dedicated_workspace_id"] as? String, expectedSessionID)
        XCTAssertEqual(updatedDefaults["dedicated_workspace_open"] as? Bool, true)
        XCTAssertEqual(dedicated.workspaceName, "Ops Automation")

        let updatedText = ControlCLIFormatter.formatFeishu(updatedResp, subcommand: "schedule.defaults")
        XCTAssertTrue(updatedText.contains("Dedicated Workspace: on"), updatedText)
        XCTAssertTrue(updatedText.contains("Workspace Name: Ops Automation"), updatedText)
        XCTAssertTrue(updatedText.contains("Dedicated Workspace Session: \(expectedSessionID) (open)"), updatedText)

        // Blank --workspace-name via CLI resets to localized default and renames open session
        let resetNameResp = try await invoke([
            "feishu", "schedule", "defaults",
            "--workspace-name", "   "
        ])
        let resetDefaults = try XCTUnwrap(resetNameResp["defaults"] as? [String: Any])
        XCTAssertEqual(resetDefaults["workspace_name"] as? String, "Scheduled Tasks")
        XCTAssertEqual(dedicated.workspaceName, "Scheduled Tasks")

        // Close dedicated session -> defaults JSON/text report open=false / (closed)
        dedicated.closeAll()
        let closedResp = try await invoke(["feishu", "schedule", "defaults"])
        let closedDefaults = try XCTUnwrap(closedResp["defaults"] as? [String: Any])
        XCTAssertEqual(closedDefaults["dedicated_workspace_id"] as? String, expectedSessionID)
        XCTAssertEqual(closedDefaults["dedicated_workspace_open"] as? Bool, false)
        let closedText = ControlCLIFormatter.formatFeishu(closedResp, subcommand: "schedule.defaults")
        XCTAssertTrue(closedText.contains("Dedicated Workspace Session: \(expectedSessionID) (closed)"), closedText)

        // Settings defaults draft round-trip & validation
        var draft = FeishuScheduleDefaultsDraft(preferences: coordinator.preferences)
        XCTAssertTrue(draft.useDedicatedWorkspace)
        XCTAssertEqual(draft.workspaceName, "Scheduled Tasks")
        XCTAssertFalse(draft.isDirty(comparedTo: coordinator.preferences))

        draft.useDedicatedWorkspace = false
        draft.workspaceName = "Custom Space"
        XCTAssertTrue(draft.isDirty(comparedTo: coordinator.preferences))
        let input = try draft.buildUpdateInput()
        XCTAssertFalse(input.useDedicatedWorkspace)
        XCTAssertEqual(input.workspaceName, "Custom Space")

        draft.workspaceName = "   "
        let blankInput = try draft.buildUpdateInput()
        XCTAssertEqual(blankInput.workspaceName, "Scheduled Tasks")

        draft.workspaceName = String(repeating: "w", count: 61)
        XCTAssertThrowsError(try draft.buildUpdateInput())

        // Localization check for new Chinese strings
        Localization.shared.set(.simplifiedChinese)
        XCTAssertEqual(L("Dedicated Workspace"), "独立工作区")
        XCTAssertEqual(L("Workspace Name"), "工作区名称")
        XCTAssertEqual(L("Scheduled Tasks"), "定时任务")
    }
}
