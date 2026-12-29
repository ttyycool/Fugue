import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// A tab kept working by background work alone (Claude Code waiting on its subagents, a finished
/// turn's shells) shows the same working dots as a tab whose agent works, in the sidebar by
/// session and in Activity, and the header shows the working pill saying what it waits on.
@MainActor
final class DeckBackgroundWorkDotsTests: XCTestCase {
    private func status(_ id: String, msg: String = "", title: String = "", state: Int = 1) -> DeckProgramStatus {
        DeckProgramStatus(id: id, state: state, kind: 0, progress: 0, app: "claude-code", message: msg, title: title,
                          updated_at_ms: Int64(Date().timeIntervalSince1970 * 1000))
    }

    private func tab(_ id: String, label: String, statuses: [String: DeckProgramStatus]) -> DeckWindowSnapshot {
        let block = DeckBlockSnapshot(
            block_id: "block:\(id)", window_id: "window:\(id)", session_id: "session:dots", title: "✳ Claude Code", label: nil,
            program_name: "claude", cwd: "/tmp", cols: 120, rows: 40, pid: 0, foreground_group: 0,
            starting: false, exited: nil, output_seq: 1, statuses: statuses
        )
        return DeckWindowSnapshot(window_id: "window:\(id)", session_id: "session:dots", label: label, focused_block_id: block.block_id, blocks: [block])
    }

    /// The window with a tab waiting on its subagents (selected: sidebar, header and strip), one
    /// whose turn ended with a shell running, one working and one done.
    private func waitingWindow(dark: Bool = false, activity: Bool = false) throws -> (NSWindow, NSHostingView<AnyView>, DeckStore) {
        let store = DeckStore(autoStart: false, localControlDirectory: NSTemporaryDirectory() + "deck-dots-\(UUID().uuidString)")
        var waiting = ["a04b8b6ac2e4becff": status("a04b8b6ac2e4becff", title: "Fix Deck extra tab"),
                       "a1c264860f0c4b966": status("a1c264860f0c4b966", title: "Show pasted images")]
        waiting[""] = status("")
        let windows = [
            tab("wait", label: "等待后台 agent", statuses: waiting),
            tab("ended", label: "本轮已结束", statuses: ["": status("", msg: "1 shell still running"), "bq1": status("bq1", title: "sleep 90")]),
            tab("busy", label: "普通思考中", statuses: ["": status("", msg: "Thinking")]),
            tab("done", label: "已完成", statuses: ["": status("", state: 2)]),
        ]
        let session = DeckSessionSnapshot(session_id: "session:dots", label: "Work", cwd: "/tmp", active_window_id: "window:wait", revision: 1, windows: windows)
        let idx = try XCTUnwrap(store.hosts.firstIndex { $0.config.isLocal })
        store.hosts[idx].isConnected = true
        store.hosts[idx].sessions = [session]
        store.hosts[idx].allSessions = [session]
        let host = DeckHostConfig.localMac.id
        for win in windows {
            let key = DeckStore.threadKey(hostID: host, sessionID: "session:dots", windowID: win.window_id)
            store.threadActivityByKey[key] = win.blocks[0].statusActivity ?? .idle
            store.workingSinceByThread[key] = Date().addingTimeInterval(-60)
        }
        store.selectedHostID = host
        store.selectedSessionID = "session:dots"
        store.selectedWindowID = "window:wait"
        if activity { store.toggleSidebarActivity() }
        var transcript = DeckStructuredTranscript(
            agent_name: "Claude Code", activity: .working, source: "track_a_claude", source_path: nil, approval: nil,
            turns: [DeckTranscriptTurn(id: "u1", kind: .user, text: "分给后台 subagent 处理。"),
                    DeckTranscriptTurn(id: "a1", kind: .assistant, text: "开了 2 个 subagent 在后台处理。")],
            viewport_tail: ""
        )
        transcript.own_turn_over = true
        store.activeTranscript = transcript

        let size = NSSize(width: 1180, height: 640)
        let hosting = NSHostingView(rootView: AnyView(
            DeckRootView(store: store, palette: dark ? .dark : .light, onNewThread: { _, _, _ in }, onAddRemoteHost: {})
                .frame(width: size.width, height: size.height)
        ))
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = hosting
        window.orderFrontRegardless()
        return (window, hosting, store)
    }

    private func dots(in view: NSView) -> [DeckWorkingDotsNSView] {
        var out: [DeckWorkingDotsNSView] = []
        if let dots = view as? DeckWorkingDotsNSView { out.append(dots) }
        for sub in view.subviews { out += dots(in: sub) }
        return out
    }

    private func settle(_ hosting: NSView, _ seconds: TimeInterval = 1.0) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)); hosting.layoutSubtreeIfNeeded() }
    }

    func testTabsKeptWorkingByBackgroundWorkShowTheWorkingDots() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        for activity in [false, true] {
            let (window, hosting, store) = try waitingWindow(activity: activity)
            defer { window.orderOut(nil); window.contentView = nil; store.shutdownAllTransports() }
            settle(hosting)
            // The waiting tab, the ended tab and the working tab; not the done one.
            XCTAssertEqual(dots(in: hosting).count, 3, activity ? "Activity" : "by session")
            let key = DeckStore.threadKey(hostID: DeckHostConfig.localMac.id, sessionID: "session:dots", windowID: "window:wait")
            XCTAssertEqual(store.backgroundWork(forThreadKey: key, block: store.selectedBlock)?.phase, .waitingForAgents)
        }
    }

    /// With `FUGUE_DECK_RENDER_DIR` set, saves the window with a tab waiting on its subagents
    /// selected (the sidebar's dots, the header's pill and the conversation's strip), light and
    /// dark, by session and with Activity: `bg-window-*.png`. Skipped otherwise.
    func testRenderWaitingWindow() throws {
        guard let out = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        NSApplication.shared.setActivationPolicy(.accessory)
        for activity in [false, true] {
            for dark in [false, true] {
                let (window, hosting, store) = try waitingWindow(dark: dark, activity: activity)
                defer { window.orderOut(nil); window.contentView = nil; store.shutdownAllTransports() }
                settle(hosting)
                let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
                hosting.cacheDisplay(in: hosting.bounds, to: rep)
                try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                    .write(to: URL(fileURLWithPath: out).appendingPathComponent("bg-window-\(activity ? "activity" : "rows")-\(dark ? "dark" : "light").png"))
            }
        }
    }
}
