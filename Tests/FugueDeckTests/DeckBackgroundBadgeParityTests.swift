import AppKit
import SwiftUI
import XCTest
import FugueStatusGlyphs
@testable import FugueDeck

/// Deck's rows read a terminal's records as Fugue's tab rows do and show the working dots in the
/// same cases, background work alone included (no other mark): the cases are Fugue's
/// (`BackgroundBadgeParityTests`), read as Deck reads Fugue's control socket. Also saves Deck's
/// rows next to Fugue's for a side-by-side look.
@MainActor
final class DeckBackgroundBadgeParityTests: XCTestCase {
    private func cases() throws -> [[String: Any]] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("FugueTests/Fixtures/background-badge-cases.json")
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        return try XCTUnwrap(root["cases"] as? [[String: Any]])
    }

    private func block(_ statuses: [String: DeckProgramStatus], id: String = "parity") -> DeckBlockSnapshot {
        DeckBlockSnapshot(
            block_id: "block:\(id)", window_id: "window:\(id)", session_id: "session:bg", title: "✳ Claude Code", label: nil,
            program_name: "claude", cwd: "/tmp", cols: 120, rows: 40, pid: 0, foreground_group: 0,
            starting: false, exited: nil, output_seq: 1, statuses: statuses
        )
    }

    func testTheSharedCasesShowTheSameDotsAsFugue() throws {
        let cases = try cases()
        XCTAssertGreaterThanOrEqual(cases.count, 10)
        for c in cases {
            let name = c["name"] as? String ?? ""
            let records = try XCTUnwrap(c["records"] as? [String: [String: Any]], name)
            let statuses = records.reduce(into: [String: DeckProgramStatus]()) {
                $0[$1.key] = DeckProgramStatus.parse(id: $1.key, record: $1.value)
            }
            let work = block(statuses).backgroundWork
            XCTAssertEqual(work?.phase.rawValue, c["phase"] as? String, name)
            if let dots = c["dots"] as? Bool {
                // The sidebar row's rule, with the state Deck infers from the records.
                let activity = block(statuses).statusActivity ?? .idle
                XCTAssertEqual(DeckSidebarThreadRowView.showsWorkingDots(activity: activity, backgroundNote: work?.rowNote), dots, name)
            }
            // The shared classifier, fed the same fields, agrees with Deck's own model.
            let resting = c["phase"] as? String == "alongside" ? nil : c["phase"] as? String
            XCTAssertEqual(BackgroundWorkClassifier.restingPhase(statuses.mapValues(\.backgroundRecord))?.rawValue, resting, name)
            XCTAssertEqual(work?.rowNote != nil, resting != nil, name)
        }
    }

    /// The same cases reported to a real fugue-server (`activity.v1`, rollout step 8): its
    /// activity, as Deck renders it from the server, shows the working dots and the background phase the
    /// cases expect (D5: background work alone is working).
    func testTheSharedBackgroundCasesComeOutOfTheServerAsDeckShowsThem() async throws {
        let cases = try cases()
        let server = try DeckTestFugueServer.startServer()
        defer { server.stop() }
        let client = try await DeckTestFugueServer.connectedClient(server)
        defer { client.disconnect() }

        var blockByCase: [String: String] = [:]
        for c in cases {
            let name = c["name"] as? String ?? ""
            let records = try XCTUnwrap(c["records"] as? [String: [String: Any]], name)
            let reports = records.sorted { $0.key < $1.key }.map { DeckTestFugueServer.osc($0.key, $0.value) }.joined()
            let created = try await client.rpcRaw(method: "session.create", params: [
                "cwd": server.dir, "command": ["/bin/sh", "-c", "printf '\(reports)'; exec sleep 600"],
            ])
            let session = try JSONSerialization.jsonObject(with: created) as? [String: Any]
            let block = ((session?["windows"] as? [[String: Any]])?.first?["blocks"] as? [[String: Any]])?.first?["block_id"] as? String
            blockByCase[name] = try XCTUnwrap(block, name)
        }
        // Read until every case has reported and nothing changed between two reads (a report
        // may reach the server in more than one piece).
        var activities: [String: DeckServerActivity] = [:]
        var previous: [String: DeckServerActivity] = [:]
        try await DeckTestFugueServer.waitUntil("every case reported and settled", timeout: 15) {
            let blocks = try await client.fetchState().sessions.flatMap(\.windows).flatMap(\.blocks)
            previous = activities
            activities = [:]
            for (name, id) in blockByCase {
                if let block = blocks.first(where: { $0.block_id == id }), let a = block.activity, a.rev > 0 { activities[name] = a }
            }
            if activities.count == cases.count && activities == previous { return true }
            try await Task.sleep(nanoseconds: 250_000_000)
            return false
        }
        for c in cases {
            let name = c["name"] as? String ?? ""
            let a = try XCTUnwrap(activities[name], name)
            let work = a.backgroundWork
            guard let dots = c["dots"] as? Bool else { continue }
            XCTAssertEqual(work?.phase.rawValue, c["phase"] as? String, name)
            XCTAssertEqual(DeckSidebarThreadRowView.showsWorkingDots(activity: a.deckState, backgroundNote: work?.rowNote), dots, name)
            if work?.rowNote != nil {
                XCTAssertTrue(a.phase == .working || a.phase == .blocked, "\(name): background work alone is working, not \(a.phase)")
            }
        }
    }

    // MARK: Side by side with Fugue

    private let start = Date()

    private func status(_ state: Int, msg: String = "", title: String = "") -> DeckProgramStatus {
        var record = DeckProgramStatus(id: "", state: state, kind: 0, progress: 0, app: "claude-code", message: msg, title: title,
                                       updated_at_ms: Int64(start.timeIntervalSince1970 * 1000))
        if (2...4).contains(state) { record.seen = true }
        return record
    }

    private func tab(_ id: String, label: String, statuses: [String: DeckProgramStatus]) -> DeckWindowSnapshot {
        let b = block(statuses, id: id)
        return DeckWindowSnapshot(window_id: b.window_id, session_id: "session:bg", label: label, focused_block_id: b.block_id, blocks: [b])
    }

    private func render(_ store: DeckStore, dark: Bool, name: String, to dir: String) throws {
        let palette: DeckPalette = dark ? .dark : .light
        let size = NSSize(width: store.sidebarWidth, height: 380)
        let hosting = NSHostingView(rootView: AnyView(
            DeckSidebarView(store: store, palette: palette, onNewThread: { _, _, _ in }, onAddRemoteHost: {})
                .frame(width: size.width, height: size.height)
        ))
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = hosting
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil }
        let deadline = Date().addingTimeInterval(0.6)
        while Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)); hosting.layoutSubtreeIfNeeded() }
        let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
    }

    /// With `FUGUE_DECK_RENDER_DIR` set, saves Deck's sidebar (by session and Activity) in light
    /// and dark with the tabs of Fugue's `testRenderBackgroundRows`: `deck-bg-rows-*.png`,
    /// `deck-bg-activity-*.png`. Skipped otherwise.
    func testRenderBackgroundRows() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        NSApplication.shared.setActivationPolicy(.accessory)
        let store = DeckStore(autoStart: false, localControlDirectory: NSTemporaryDirectory() + "deck-bg-\(UUID().uuidString)")
        defer { store.shutdownAllTransports() }
        var waiting = ["a04b8b6ac2e4becff": status(1, title: "Fix Deck extra tab"), "a1c264860f0c4b966": status(1, title: "Show pasted images")]
        waiting[""] = status(1)
        let windows = [
            tab("done", label: "已完成", statuses: ["": status(2)]),
            tab("working", label: "思考中", statuses: ["": status(1, msg: "Thinking")]),
            tab("waiting", label: "等待后台 agent", statuses: waiting),
            tab("shell", label: "本轮已结束", statuses: ["": status(1, msg: "1 shell still running"), "bq1": status(1, title: "sleep 90")]),
        ]
        let session = DeckSessionSnapshot(session_id: "session:bg", label: "tmp", cwd: "/tmp", active_window_id: "window:done", revision: 1, windows: windows)
        let idx = try XCTUnwrap(store.hosts.firstIndex { $0.config.isLocal })
        store.hosts[idx].isConnected = true
        store.hosts[idx].sessions = [session]
        store.hosts[idx].allSessions = [session]
        let host = DeckHostConfig.localMac.id
        for win in windows {
            let key = DeckStore.threadKey(hostID: host, sessionID: "session:bg", windowID: win.window_id)
            store.threadActivityByKey[key] = win.blocks[0].statusActivity ?? .idle
        }
        store.selectedHostID = host
        store.selectedSessionID = "session:bg"
        store.selectedWindowID = "window:done"
        for activity in [false, true] {
            if activity { store.toggleSidebarActivity() }
            for dark in [false, true] {
                try render(store, dark: dark, name: "deck-bg-\(activity ? "activity" : "rows")-\(dark ? "dark" : "light").png", to: dir)
            }
        }
    }
}
