import AppKit
import SwiftUI
import XCTest
@testable import Fugue
import FugueTestDefaults

final class FeishuScheduleSettingsTabTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        if ProcessInfo.processInfo.environment["FUGUE_BACKGROUND_FIXTURE"] == "1" {
            _ = NSApplication.shared.setActivationPolicy(.prohibited)
        }
        Localization.shared.set(.english)
        suiteName = TestDefaults.name("local.fugue.schedule-settings-tab-p16.\(UUID().uuidString)")
        defaults = TestDefaults.suite(suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        Localization.shared.set(.english)
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    // MARK: - 1. SettingsPage Metadata, Icon, Title, and Sidebar Order

    func testSettingsPageSchedulesTitleIconAssetAndSidebarOrder() {
        XCTAssertEqual(SettingsPage.schedules.rawValue, "schedules")
        XCTAssertEqual(SettingsPage.schedules.id, "schedules")
        XCTAssertEqual(SettingsPage.schedules.title, "Scheduled Tasks")
        XCTAssertEqual(SettingsPage.schedules.symbol, "calendar.badge.clock")
        XCTAssertEqual(SettingsPage.schedules.asset, "SettingsIconSchedules")

        // SF Symbol must exist on macOS; SettingsArt has no the reference app asset for schedules so it falls back cleanly to SF Symbol.
        XCTAssertNotNil(
            NSImage(systemSymbolName: SettingsPage.schedules.symbol, accessibilityDescription: nil),
            "SF Symbol \(SettingsPage.schedules.symbol) must be available on macOS"
        )
        XCTAssertNil(SettingsArt.image(SettingsPage.schedules.asset, dark: false))
        XCTAssertNil(SettingsArt.image(SettingsPage.schedules.asset, dark: true))

        // Order: placed immediately after Integrations in both allCases and sidebar groups.
        XCTAssertEqual(
            SettingsPage.allCases,
            [.interface, .themes, .terminal, .shortcuts, .integrations, .schedules, .remoteHosts, .notifications, .developer]
        )
        let flatSidebar = WorkspaceSettingsSidebar.sidebarPageGroups.flatMap { $0 }
        XCTAssertEqual(flatSidebar, SettingsPage.allCases)
        let integrationsIdx = flatSidebar.firstIndex(of: .integrations)
        let schedulesIdx = flatSidebar.firstIndex(of: .schedules)
        XCTAssertEqual(schedulesIdx, integrationsIdx.map { $0 + 1 })

        // Localization: English "Scheduled Tasks", Simplified Chinese "定时任务".
        Localization.shared.set(.english)
        XCTAssertEqual(L(SettingsPage.schedules.title), "Scheduled Tasks")
        Localization.shared.set(.simplifiedChinese)
        XCTAssertEqual(L(SettingsPage.schedules.title), "定时任务")

        // Existing pages keep their original titles and SettingsArt asset names.
        XCTAssertEqual(SettingsPage.integrations.title, "Integrations")
        XCTAssertEqual(SettingsPage.integrations.asset, "SettingsIconIntegrations")
        XCTAssertEqual(SettingsPage.notifications.asset, "SettingsIconNotifications")
        XCTAssertEqual(SettingsPage.developer.asset, "SettingsIconDeveloper")
    }

    // MARK: - 2. Settings Search Attribution & Navigation

    func testSettingsSearchRoutesScheduledTaskEntriesToSchedulesPageInEnglishAndChinese() throws {
        // No scheduled-task search entry should remain under Integrations.
        let misplaced = SettingsSearchEntry.all.filter {
            $0.page == .integrations && ($0.id.contains("schedule") || $0.title == "Scheduled Tasks")
        }
        XCTAssertTrue(
            misplaced.isEmpty,
            "Scheduled task search entries must not remain under .integrations: \(misplaced.map(\.id))"
        )

        let requiredQueries = ["定时任务", "计划任务", "schedule", "cron", "scheduled tasks"]

        for language in [AppLanguage.english, .simplifiedChinese] {
            Localization.shared.set(language)
            let navigation = SettingsNavigation()

            for query in requiredQueries {
                navigation.query = query
                let match = navigation.results.first { $0.id == "feishu-scheduled-tasks" }
                let entry = try XCTUnwrap(match, "Expected feishu-scheduled-tasks for query '\(query)' in \(language)")
                XCTAssertEqual(entry.page, .schedules, "Query '\(query)' in \(language) must route to .schedules")
                XCTAssertEqual(entry.target, "feishu-scheduled-tasks")
                XCTAssertEqual(entry.breadcrumb, "Scheduled Tasks")
                XCTAssertTrue(navigation.resultPages.contains(.schedules))
            }

            // Clicking the search result jumps directly to the Scheduled Tasks page and preserves Back-to-Search.
            navigation.query = language == .simplifiedChinese ? "定时任务" : "scheduled tasks"
            let first = try XCTUnwrap(navigation.results.first)
            XCTAssertEqual(first.id, "feishu-scheduled-tasks")
            XCTAssertEqual(first.page, .schedules)
            navigation.select(first.page, target: first.target)
            XCTAssertEqual(navigation.page, .schedules)
            XCTAssertEqual(navigation.route.focusTarget, "feishu-scheduled-tasks")
            XCTAssertEqual(navigation.route.title, "Scheduled Tasks")
            XCTAssertFalse(navigation.route.search)
            navigation.back()
            XCTAssertTrue(navigation.route.search)
        }

        // Schedule Defaults search entry also belongs to .schedules.
        Localization.shared.set(.simplifiedChinese)
        let defaultsNav = SettingsNavigation()
        defaultsNav.query = "独立工作区"
        let defaultsEntry = try XCTUnwrap(defaultsNav.results.first { $0.id == "feishu-schedule-defaults" })
        XCTAssertEqual(defaultsEntry.page, .schedules)
        XCTAssertEqual(defaultsEntry.target, "feishu-schedule-defaults")
    }

    // MARK: - 3. Deep Link Routing (`fugue://` & `fugue-dev://`) & Settings Window Presentation

    @MainActor
    func testDeepLinkRoutingSupportsSchedulesAndPreservesIntegrations() throws {
        let productionPlist: [String: Any] = ["CFBundleURLTypes": [[
            "CFBundleURLSchemes": ["fugue"]
        ]]]
        let devPlist: [String: Any] = ["CFBundleURLTypes": [[
            "CFBundleURLSchemes": ["fugue-dev"]
        ]]]

        // fugue://settings/schedules (case-insensitive path)
        XCTAssertEqual(
            AppDelegate.deepLinkDestination(for: try XCTUnwrap(URL(string: "fugue://settings/schedules")), infoDictionary: productionPlist),
            .settings(.schedules)
        )
        XCTAssertEqual(
            AppDelegate.deepLinkDestination(for: try XCTUnwrap(URL(string: "fugue://settings/SCHEDULES")), infoDictionary: nil),
            .settings(.schedules)
        )

        // fugue-dev://settings/schedules accepted in dev builds, ignored in production builds
        XCTAssertEqual(
            AppDelegate.deepLinkDestination(for: try XCTUnwrap(URL(string: "fugue-dev://settings/schedules")), infoDictionary: devPlist),
            .settings(.schedules)
        )
        XCTAssertNil(
            AppDelegate.deepLinkDestination(for: try XCTUnwrap(URL(string: "fugue-dev://settings/schedules")), infoDictionary: productionPlist)
        )

        // fugue://settings/integrations & fugue-dev://settings/integrations remain unchanged
        XCTAssertEqual(
            AppDelegate.deepLinkDestination(for: try XCTUnwrap(URL(string: "fugue://settings/integrations")), infoDictionary: productionPlist),
            .settings(.integrations)
        )
        XCTAssertEqual(
            AppDelegate.deepLinkDestination(for: try XCTUnwrap(URL(string: "fugue-dev://settings/integrations")), infoDictionary: devPlist),
            .settings(.integrations)
        )

        // End-to-end AppDelegate.presentSettings routes through WorkspaceSettingsWindow properly.
        defaults.set("off", forKey: "animationStyle")
        let delegate = AppDelegate()
        delegate.preferencesOverride = defaults
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let hostWindow = WorkspaceWindow(model: model)
        hostWindow.alphaValue = 0
        hostWindow.orderBack(nil)
        defer {
            model.showSettings = false
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            hostWindow.close()
            model.closeAll()
        }

        delegate.presentSettings(for: model, page: .schedules, activate: false)
        XCTAssertEqual(model.pendingSettingsPage, .schedules)
        XCTAssertTrue(model.showSettings)
        func presentedSettingsWindow() -> WorkspaceSettingsWindow? {
            NSApp.windows.compactMap { $0 as? WorkspaceSettingsWindow }.first { $0.workspaceModel === model }
        }
        let deadline = Date().addingTimeInterval(3)
        while presentedSettingsWindow() == nil, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }

        let settingsWindow = try XCTUnwrap(presentedSettingsWindow())
        XCTAssertEqual(settingsWindow.settingsNavigation?.page, .schedules)
        XCTAssertEqual(settingsWindow.title, "Settings - Scheduled Tasks")

        // Deep link to integrations still navigates to .integrations
        settingsWindow.settingsNavigation?.open(.integrations)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(settingsWindow.settingsNavigation?.page, .integrations)
        XCTAssertEqual(settingsWindow.title, "Settings - Integrations")

        // Localized title updates in Simplified Chinese
        Localization.shared.set(.simplifiedChinese)
        settingsWindow.settingsNavigation?.open(.schedules)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(settingsWindow.title, "设置 - 定时任务")
    }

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
