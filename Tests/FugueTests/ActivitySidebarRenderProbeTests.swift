import AppKit
import XCTest
@testable import Fugue
import FugueTestDefaults

/// With `FUGUE_DECK_RENDER_DIR` set, saves Fugue's sidebar with Show Activity on, light and dark
/// in Simplified Chinese (`fugue-activity-light.png`, `fugue-activity-dark.png`), for a side-by-side look with Fugue
/// Deck's Activity list (`DeckSidebarActivityRenderProbeTests`, same tabs). The fixture is
/// `ActivitySidebarStableOrderTests`'s: two sessions, one Blocked, Failed, Working and Done tab
/// each, and a quiet tab Activity leaves out. Skipped otherwise.
final class ActivitySidebarRenderProbeTests: XCTestCase {
    private func spin(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    /// The Activity list's group titles and a blocked row's "Waiting for you" follow the
    /// interface language (they were drawn in English in Simplified Chinese).
    func testActivityRowTextIsLocalized() {
        let language = Localization.shared.language
        Localization.shared.set(.simplifiedChinese)
        defer { Localization.shared.set(language) }
        XCTAssertEqual(TabActivityDetail(session: "Fugue", age: "now", state: .blocked).line, "等待你操作")
        XCTAssertEqual(TabActivityDetail(session: "Fugue", age: "now", state: .done).line, "Fugue")
        XCTAssertEqual(WorkspaceModel.activityPriorityGroups.map { L($0.title) }, ["等待中", "出错", "运行中", "已完成"])
    }

    func testRenderActivitySidebar() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        // Fugue in Simplified Chinese, as the user runs it (tests otherwise resolve to English).
        let language = Localization.shared.language
        Localization.shared.set(.simplifiedChinese)
        defer { Localization.shared.set(language) }
        let suite = TestDefaults.name("fugue-activity-render-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defaults.set("left", forKey: "tabStyle")
        // The workspace applies its saved language (`AppLanguage.defaultsKey`) as it starts.
        defaults.set(AppLanguage.simplifiedChinese.rawValue, forKey: AppLanguage.defaultsKey)
        let store = WorkspaceSessionStore()
        let sessionA = WorkspaceModel(cwd: "/tmp", defaults: defaults, sessionStore: store)
        let sessionB = WorkspaceModel(cwd: "/tmp", defaults: defaults, sessionStore: store)
        let window = WorkspaceWindow(model: sessionA)
        defer {
            window.close()
            sessionA.closeAll(); sessionB.closeAll()
            defaults.removeTestSuite(named: suite)
        }
        window.alphaValue = 0; window.orderBack(nil)
        sessionA.tabStyle = .left
        sessionA.sidebarVisible = true
        let doneTab = try XCTUnwrap(sessionA.selectedTab)
        sessionA.newTab()
        let workingTab = try XCTUnwrap(sessionA.selectedTab)
        sessionA.newTab()
        sessionA.selectTab(doneTab)
        let failedTab = try XCTUnwrap(sessionB.selectedTab)
        sessionB.newTab()
        let blockedTab = try XCTUnwrap(sessionB.selectedTab)
        sessionB.selectTab(failedTab)
        // Shells clear transient reports as they start; report once they are up.
        spin(0.5)
        let start = Date()
        func report(_ session: WorkspaceModel, _ tab: UUID, label: String, state: Int, app: String, age: TimeInterval = 0) throws {
            let index = try XCTUnwrap(session.tabs.firstIndex { $0.id == tab })
            session.tabs[index].label = label
            let pane = try XCTUnwrap(session.panes[session.tabs[index].focused])
            pane.statuses = ["agent": ProgramStatus(id: "agent", state: state, kind: 0, progress: 0, app: app, message: "",
                                                    since: start.addingTimeInterval(-age))]
        }
        // Working and Blocked are transient: a shell still starting clears them, so they are
        // reported again before each capture.
        func reportAll() throws {
            try report(sessionA, doneTab, label: "Done", state: 2, app: "claude", age: 180)
            try report(sessionA, workingTab, label: "Working", state: 1, app: "claude")
            try report(sessionB, failedTab, label: "Failed", state: 4, app: "codex")
            try report(sessionB, blockedTab, label: "Blocked", state: 3, app: "codex")
        }
        spin(1.0)
        try reportAll()
        sessionA.toggleActivity()
        XCTAssertTrue(sessionA.sidebarShowsActivity)
        XCTAssertEqual(L("Blocked"), "等待中", "Fugue runs in Simplified Chinese")

        let root = try XCTUnwrap(window.contentView)
        for dark in [false, true] {
            sessionA.colorScheme = dark ? .dark : .light
            sessionB.colorScheme = dark ? .dark : .light
            try reportAll()
            spin(0.6)
            root.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: root.bounds))
            root.cacheDisplay(in: root.bounds, to: bitmap)
            // The sidebar's top 480 pt.
            let scale = CGFloat(bitmap.pixelsWide) / root.bounds.width
            let crop = CGRect(x: 0, y: 0, width: sessionA.sidebarWidth * scale, height: min(480 * scale, CGFloat(bitmap.pixelsHigh)))
            let image = try XCTUnwrap(bitmap.cgImage?.cropping(to: crop))
            let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(dark ? "fugue-activity-dark.png" : "fugue-activity-light.png"))
        }
    }
}
