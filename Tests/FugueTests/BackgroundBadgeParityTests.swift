import AppKit
import XCTest
import FugueStatusGlyphs
@testable import Fugue
import FugueTestDefaults

/// Fugue's tab rows show the working dots while only background work keeps the agent working
/// (Claude Code waiting on its subagents, shells left running after its turn), as for an agent at
/// work, and read the background phase from the same records exactly as Fugue Agents does. The
/// cases are shared with Deck's `DeckBackgroundBadgeParityTests`.
final class BackgroundBadgeParityTests: XCTestCase {
    struct Case {
        let name: String
        let records: [String: [String: Any]]
        let phase: String?
        /// Whether the row shows the working dots; nil: not compared.
        let dots: Bool?
    }

    static func cases() throws -> [Case] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/background-badge-cases.json")
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        return try XCTUnwrap(root["cases"] as? [[String: Any]]).map {
            Case(name: $0["name"] as? String ?? "", records: $0["records"] as? [String: [String: Any]] ?? [:],
                 phase: $0["phase"] as? String, dots: $0["dots"] as? Bool)
        }
    }

    /// A record as Fugue holds it, from the control socket's form of it.
    static func status(_ id: String, _ record: [String: Any]) -> ProgramStatus {
        let states = ["idle", "working", "done", "blocked", "error"], kinds = ["", "permission", "question", "auth"]
        let app = record["app"] as? String ?? ""
        return ProgramStatus(id: id, state: states.firstIndex(of: record["state"] as? String ?? "") ?? 0,
                             kind: kinds.firstIndex(of: record["kind"] as? String ?? "") ?? 0, progress: -1,
                             app: app, message: record["msg"] as? String ?? "", title: record["title"] as? String ?? "",
                             ownApp: app)
    }

    static func statuses(_ c: Case) -> [String: ProgramStatus] {
        ProgramStatus.inheritingApps(Dictionary(uniqueKeysWithValues: c.records.map { ($0.key, status($0.key, $0.value)) }))
    }

    func testTheSharedCasesShowTheSameDotsAsDeck() throws {
        let cases = try Self.cases()
        XCTAssertGreaterThanOrEqual(cases.count, 10)
        let pane = try TerminalPane(cwd: "/tmp", launchCommand: TerminalLaunchCommand(arguments: ["/bin/cat"]))
        defer { pane.close() }
        for c in cases {
            let statuses = Self.statuses(c)
            pane.statuses = statuses
            if let dots = c.dots {
                // The rows draw the working dots exactly while the pane is working.
                XCTAssertEqual(pane.isWorking, dots, c.name)
            }
            // The phase while it rests on background work; the dots stand for it (VoiceOver).
            let resting = c.phase == "alongside" ? nil : c.phase
            XCTAssertEqual(pane.backgroundPhase?.rawValue, resting, c.name)
            // Deck reads these records over Fugue's control socket: the fields it classifies by
            // go out as Fugue holds them.
            for (id, status) in statuses {
                let sent = FugueEventBus.statusRecord(status)
                XCTAssertEqual(sent["state"] as? String, c.records[id]?["state"] as? String, "\(c.name) \(id)")
                XCTAssertEqual(sent["app"] as? String ?? "", status.app, "\(c.name) \(id)")
                XCTAssertEqual(sent["msg"] as? String ?? "", status.message, "\(c.name) \(id)")
                XCTAssertEqual(sent["title"] as? String ?? "", status.title, "\(c.name) \(id)")
            }
        }
    }

    /// The "N shell still running" record keeps the tab under Working with its dots, as Deck
    /// files and draws it.
    func testBackgroundWorkStaysUnderWorkingWithTheDots() throws {
        let pane = try TerminalPane(cwd: "/tmp", launchCommand: TerminalLaunchCommand(arguments: ["/bin/cat"]))
        defer { pane.close() }
        pane.statuses = ["": ProgramStatus(id: "", state: 1, kind: 0, progress: -1, app: "claude-code", message: "1 shell still running", ownApp: "claude-code")]
        XCTAssertTrue(pane.isWorking)
        XCTAssertEqual(pane.backgroundPhase, .turnEnded)
        pane.statuses = ["": ProgramStatus(id: "", state: 2, kind: 0, progress: -1, app: "claude-code", message: "", ownApp: "claude-code")]
        XCTAssertFalse(pane.isWorking)
        XCTAssertNil(pane.backgroundPhase, "done: no dots, no background phase")
    }

    /// With `FUGUE_DECK_RENDER_DIR` set, saves Fugue's sidebar (by session and with Show Activity)
    /// in light and dark with a working tab, one waiting on its subagents, one whose turn ended with
    /// a shell running (all three with the working dots) and a done one: `fugue-bg-rows-*.png`,
    /// `fugue-bg-activity-*.png`, beside Deck's `deck-bg-*.png` (same tabs). Skipped otherwise.
    func testRenderBackgroundRows() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        let language = Localization.shared.language
        Localization.shared.set(.simplifiedChinese)
        defer { Localization.shared.set(language) }
        let suite = TestDefaults.name("fugue-bg-render-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defaults.set("left", forKey: "tabStyle")
        defaults.set(AppLanguage.simplifiedChinese.rawValue, forKey: AppLanguage.defaultsKey)
        let store = WorkspaceSessionStore()
        let session = WorkspaceModel(cwd: "/tmp", defaults: defaults, sessionStore: store)
        let window = WorkspaceWindow(model: session)
        defer {
            window.close()
            session.closeAll()
            defaults.removeTestSuite(named: suite)
        }
        window.alphaValue = 0; window.orderBack(nil)
        session.tabStyle = .left
        session.sidebarVisible = true
        let doneTab = try XCTUnwrap(session.selectedTab)
        session.newTab(); let workingTab = try XCTUnwrap(session.selectedTab)
        session.newTab(); let waitingTab = try XCTUnwrap(session.selectedTab)
        session.newTab(); let shellTab = try XCTUnwrap(session.selectedTab)
        session.selectTab(doneTab)
        // A shell's first prompt clears working reports: report once every shell has shown it.
        let ready = Date().addingTimeInterval(10)
        while Date() < ready, !session.tabs.allSatisfy({ session.panes[$0.focused]?.hasObservedShellPrompt == true }) {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        let start = Date()
        func report(_ tab: UUID, label: String, _ records: [String: ProgramStatus]) throws {
            let index = try XCTUnwrap(session.tabs.firstIndex { $0.id == tab })
            session.tabs[index].label = label
            let pane = try XCTUnwrap(session.panes[session.tabs[index].focused])
            pane.statuses = records.mapValues { var s = $0; s.since = start; return s }
        }
        func record(_ id: String, _ state: Int, msg: String = "", title: String = "") -> (String, ProgramStatus) {
            (id, ProgramStatus(id: id, state: state, kind: 0, progress: -1, app: "claude-code", message: msg, title: title, ownApp: "claude-code"))
        }
        func reportAll() throws {
            try report(doneTab, label: "已完成", Dictionary(uniqueKeysWithValues: [record("", 2)]))
            try report(workingTab, label: "思考中", Dictionary(uniqueKeysWithValues: [record("", 1, msg: "Thinking")]))
            try report(waitingTab, label: "等待后台 agent", Dictionary(uniqueKeysWithValues: [
                record("", 1), record("a04b8b6ac2e4becff", 1, title: "Fix Deck extra tab"), record("a1c264860f0c4b966", 1, title: "Show pasted images"),
            ]))
            try report(shellTab, label: "本轮已结束", Dictionary(uniqueKeysWithValues: [
                record("", 1, msg: "1 shell still running"), record("bq1", 1, title: "sleep 90"),
            ]))
        }
        let root = try XCTUnwrap(window.contentView)
        func capture(_ name: String) throws {
            root.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: root.bounds))
            root.cacheDisplay(in: root.bounds, to: bitmap)
            let scale = CGFloat(bitmap.pixelsWide) / root.bounds.width
            let crop = CGRect(x: 0, y: 0, width: session.sidebarWidth * scale, height: min(300 * scale, CGFloat(bitmap.pixelsHigh)))
            let image = try XCTUnwrap(bitmap.cgImage?.cropping(to: crop))
            let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
        }
        for showActivity in [false, true] {
            if session.sidebarShowsActivity != showActivity { session.toggleActivity() }
            for dark in [false, true] {
                session.colorScheme = dark ? .dark : .light
                try reportAll()
                RunLoop.main.run(until: Date().addingTimeInterval(0.6))
                let panes = session.tabs.compactMap { session.panes[$0.focused] }
                XCTAssertEqual(panes.filter(\.isWorking).count, 3, "working, waiting and shell tabs show the dots")
                XCTAssertEqual(panes.compactMap(\.backgroundPhase).map(\.rawValue).sorted(), ["turnEnded", "waitingForAgents"])
                try capture("fugue-bg-\(showActivity ? "activity" : "rows")-\(dark ? "dark" : "light").png")
            }
        }
    }
}
