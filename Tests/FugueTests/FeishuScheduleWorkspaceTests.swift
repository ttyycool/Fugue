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
        coordinator.workCalendarFileURL = nil
        return (coordinator, mock)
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

        Localization.shared.set(.english)
        let blankEnglish = FeishuBridgePreferences(scheduleUseDedicatedWorkspace: true, scheduleWorkspaceName: "")
        XCTAssertEqual(blankEnglish.scheduleWorkspaceName, "Scheduled Tasks")

        let tooLong61 = String(repeating: "b", count: 61)
        // Non-throwing init/decoder normalization truncates overlong values safely to <= 60 chars
        let normalizedOverlong = FeishuBridgePreferences(scheduleWorkspaceName: tooLong61)
        XCTAssertEqual(normalizedOverlong.scheduleWorkspaceName.count, 60)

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

        func rename(_ name: String) {
            var updated = coordinator.preferences
            updated.scheduleWorkspaceName = name
            coordinator.setPreferences(updated)
        }
        rename("AI 巡检")
        XCTAssertEqual(coordinator.preferences.scheduleWorkspaceName, "AI 巡检")
        XCTAssertEqual(dedicated.workspaceName, "AI 巡检")

        // Setting a blank name falls back to the localized default ("定时任务") and renames the open session.
        rename("   ")
        XCTAssertEqual(coordinator.preferences.resolvedScheduleWorkspaceName, "定时任务")
        XCTAssertEqual(dedicated.workspaceName, "定时任务")

        // Renaming after the dedicated session closed changes the setting only.
        dedicated.closeAll()
        rename("After Close")
        XCTAssertEqual(coordinator.preferences.scheduleWorkspaceName, "After Close")
    }
}
